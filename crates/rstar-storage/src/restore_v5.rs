//! B2：`.rstar` v5 选域恢复、journal v3 无换库规则日志与 external_sync 外部照片挂载（ADR-0112 §3）。
//!
//! - 预览按 manifest 分域读取，票据私有暂存保存 DB/照片/规则/prefs；非法选域零副作用拒绝；
//! - `settings` 单域 = 单 SQLite 事务 upsert（只覆盖备份存在键，保留本机其余键）；
//! - `rules` / `settings+rules` = journal v3 `mode=rules_only`（prepared/installing/
//!   rules_done/committed），启动恢复按阶段清理/回滚/幂等前滚；不碰 DB/照片代；
//! - 含 `ledger` 走 journal v3 换库模式（兼容 v2）：写回本机 Excluded 与合并 Settings，
//!   未选 photos 时校验候选引用键对当前代文件，缺图零副作用 `photo_missing` 可重试/确认；
//! - 含 rules 的成功提交校验并原子删除 `.rollback-incomplete`，失败保持阻断；
//! - `external_sync` 以票据私有 staging 为根校验冻结布局与共享 v1 manifest，失败保留票据。

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};

use crate::backup;
use crate::backup_package;
use crate::backup_v5::{self, V5Domain, V5Manifest, V5PhotosMode};
use crate::config_domain;
use crate::photo_package::strict_json;
use crate::photo_sync;
use crate::restore_bundle::{
    self, current_target_digests, lock_restore, preview_changed, restore_connection,
    rollback_after_rules_touched, rollback_swapped, rules_err, rules_target_fingerprint, short,
    validate_gen_name, write_current, Journal, JournalMode, Phase, RestoreAttempt, RestoreOutcome,
    RestorePreview, RuleRestoreMode, RulesOnlyPhase, RulesPhase, RulesPrepared,
    RulesRestoreOutcome, JOURNAL_FILE, TICKET_TTL_MS,
};
use crate::StorageError;

/// 稳定错误码：非法选域（空/非包内域/含 photos 无 ledger）。
pub const ERR_INVALID_DOMAIN_SELECTION: &str = "invalid_domain_selection";
/// 稳定错误码：照片模式不支持当前操作。
pub const ERR_INVALID_PHOTOS_MODE: &str = "invalid_photos_mode";
/// 稳定错误码：共享照片 manifest 畸形/重复/非法键/缺失。
pub const ERR_INVALID_PHOTO_MANIFEST: &str = "invalid_photo_manifest";
/// 稳定错误码：引用键缺图（可重试且绝不删票，错误消息附缺失键清单）。
pub const ERR_PHOTO_MISSING: &str = "photo_missing";
/// 稳定错误码：票据不存在或已失效。
pub const ERR_RESTORE_TICKET_INVALID: &str = "restore_ticket_invalid";
/// 稳定错误码：票据已过期。
pub const ERR_RESTORE_TICKET_EXPIRED: &str = "restore_ticket_expired";
/// 稳定错误码：回滚/前滚/删标记未完成，必须阻断。
pub const ERR_ROLLBACK_INCOMPLETE: &str = "rollback_incomplete";

const SHARED_PHOTO_MANIFEST_FORMAT: &str = "rstar-photo-manifest/v1";
const MAX_SHARED_PHOTO_MANIFEST_BYTES: u64 = 16 << 20;

/// v5 选域恢复结果（桥层据此映射 `RstarV5RestoreCommitDto` 与刷新矩阵）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5RestoreOutcome {
    /// 恢复前安全副本（库；仅含 ledger 且存在旧库时）
    pub safety_copy: Option<PathBuf>,
    /// 旧照片安全副本（仅选 photos 且有旧代时）
    pub safety_photos: Option<PathBuf>,
    /// 旧规则安全副本（仅选 rules 且首次提交成功时；rules_done 同票重试或启动前滚收尾
    /// 返回 None——安全副本已由首次尝试创建，其路径不写入 journal）
    pub rules_safety_copy: Option<PathBuf>,
    /// 是否替换了既有库
    pub replaced: bool,
    /// 提交后照片代名；仅含 ledger 为保留/新代名（无 CURRENT 为空串），无 ledger 为空串
    pub photos_generation: String,
    /// 是否恢复了 ledger（写实体表/换库/bump epoch）
    pub ledger_restored: bool,
    /// 包内 settings 是否已应用
    pub settings_restored: bool,
    /// 是否恢复了 rules
    pub rules_restored: bool,
    /// 是否切换了照片代
    pub photos_restored: bool,
    /// db-epoch（含 ledger 写入后的 epoch；否则 0）
    pub epoch: i64,
    /// epoch 写入时间（UTC ms；否则 0）
    pub at_ms: i64,
    /// 未选 photos 当前代缺键，或 external_sync 确认缺图时的缺失键（排序）
    pub missing_photo_keys: Vec<String>,
    /// 规范序选中的域
    pub selected_domains: Vec<V5Domain>,
    /// 包格式版本（5）
    pub format_version: u32,
    /// 包内是否携带规则段
    pub rules_in_backup: bool,
    /// 包内是否包含规则覆盖文件
    pub rule_override_present: bool,
    /// 包内受管订阅数
    pub rule_subscription_count: usize,
}

/// v5 提交尝试：保留结果与规则结果判别（与旧 [`RestoreAttempt`] 对齐）。
#[derive(Debug)]
pub struct V5RestoreAttempt {
    /// 提交结果。
    pub result: Result<V5RestoreOutcome, StorageError>,
    /// 规则结果判别（含 rules 时有效）。
    pub rules_outcome: RulesRestoreOutcome,
}

/// external_sync 挂载结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5ExternalAttach {
    /// 已匹配并校验通过的照片数
    pub matched_count: i64,
    /// 缺失键（排序；`allow_missing_photos=false` 时返回错误而非本结构）
    pub missing_photo_keys: Vec<String>,
    /// 账本明细引用键集合的 SHA-256（排序键各加 `\n`）
    pub photo_key_set_sha256: String,
}

#[allow(clippy::enum_variant_names)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum V5FailPoint {
    AfterPreparedJournal,
    AfterInstallingJournal,
    AfterRulesInstalled,
    AfterRulesDone,
    AfterSettingsApplied,
    AfterDbSwapped,
    AfterCommittedJournal,
}

#[derive(Clone)]
struct V5TicketEntry {
    staging: PathBuf,
    db_dir: Option<PathBuf>,
    manifest: V5Manifest,
    db_digest: String,
    staged_prefs: Option<PathBuf>,
    prefs_digest: Option<String>,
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
    target_rules_fingerprint: Option<String>,
    external_state: Option<V5ExternalAttach>,
}

#[derive(Clone)]
struct ExternalPresentKey {
    key: String,
    sha256: String,
    size: u64,
}

struct ExternalValidation {
    matched_count: i64,
    missing: Vec<String>,
    present: Vec<ExternalPresentKey>,
    key_set_sha256: String,
}

static V5_TICKETS: Mutex<Option<HashMap<String, V5TicketEntry>>> = Mutex::new(None);

fn v5_tickets() -> std::sync::MutexGuard<'static, Option<HashMap<String, V5TicketEntry>>> {
    V5_TICKETS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn v5_invalid(code: &str, detail: impl AsRef<str>) -> StorageError {
    StorageError::Invalid(format!("{code}: {}", detail.as_ref()))
}

fn attempt_err(err: StorageError, rules_outcome: RulesRestoreOutcome) -> V5RestoreAttempt {
    V5RestoreAttempt {
        result: Err(err),
        rules_outcome,
    }
}

fn attempt_ok(outcome: V5RestoreOutcome, rules_outcome: RulesRestoreOutcome) -> V5RestoreAttempt {
    V5RestoreAttempt {
        result: Ok(outcome),
        rules_outcome,
    }
}

fn photo_missing_error(keys: &[String]) -> StorageError {
    let encoded: Vec<String> = keys.iter().map(|key| encode_missing_key(key)).collect();
    StorageError::Invalid(format!(
        "{ERR_PHOTO_MISSING}: missing_photo_keys={}; 缺少 {} 张引用照片（可改选照片或确认允许缺失后重试）",
        encoded.join(","),
        keys.len()
    ))
}

fn encode_missing_key(key: &str) -> String {
    let mut out = String::with_capacity(key.len());
    for ch in key.chars() {
        match ch {
            '%' => out.push_str("%25"),
            ',' => out.push_str("%2C"),
            ';' => out.push_str("%3B"),
            _ => out.push(ch),
        }
    }
    out
}

fn decode_missing_key(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '%' {
            let mut look = chars.clone();
            if let (Some(a), Some(b)) = (look.next(), look.next()) {
                let decoded = match (a, b) {
                    ('2', '5') => Some('%'),
                    ('2', 'C') => Some(','),
                    ('3', 'B') => Some(';'),
                    _ => None,
                };
                if let Some(value) = decoded {
                    let _ = chars.next();
                    let _ = chars.next();
                    out.push(value);
                    continue;
                }
            }
        }
        out.push(ch);
    }
    out
}

/// 从错误文本解析 `photo_missing` 附带的缺失键清单（桥层/UI 展示用）。
pub fn missing_photo_keys_from_message(message: &str) -> Vec<String> {
    let marker = "missing_photo_keys=";
    let Some(pos) = message.find(marker) else {
        return Vec::new();
    };
    let rest = &message[pos + marker.len()..];
    let end = rest.find(';').unwrap_or(rest.len());
    let list = &rest[..end];
    if list.is_empty() {
        Vec::new()
    } else {
        list.split(',').map(decode_missing_key).collect()
    }
}

fn cleanup_ticket_and_staging(ticket: &str, staging: &Path) {
    if let Some(map) = v5_tickets().as_mut() {
        map.remove(ticket);
    }
    let _ = fs::remove_dir_all(staging);
}

fn forget_ticket(ticket: &str) {
    if let Some(map) = v5_tickets().as_mut() {
        map.remove(ticket);
    }
}

fn lookup_v5_ticket(ticket: &str) -> Result<V5TicketEntry, StorageError> {
    v5_tickets()
        .as_ref()
        .and_then(|m| m.get(ticket).cloned())
        .ok_or_else(|| v5_invalid(ERR_RESTORE_TICKET_INVALID, "恢复票据不存在或已失效"))
}

fn expired_error(ticket: &str, entry: &V5TicketEntry, now_ms: i64) -> Option<StorageError> {
    if entry.expires_ms <= now_ms {
        if unresolved_rules_done_referencing_staging(entry.db_dir.as_deref(), &entry.staging) {
            return Some(v5_invalid(
                ERR_ROLLBACK_INCOMPLETE,
                "存在未收敛的恢复日志，请先启动恢复",
            ));
        }
        cleanup_ticket_and_staging(ticket, &entry.staging);
        Some(v5_invalid(
            ERR_RESTORE_TICKET_EXPIRED,
            "恢复票据已过期，请重新预检",
        ))
    } else {
        None
    }
}

fn journal_present_at(db_dir: Option<&Path>) -> bool {
    let Some(dir) = db_dir else {
        return false;
    };
    match fs::symlink_metadata(dir.join(JOURNAL_FILE)) {
        Ok(_) => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(_) => true,
    }
}

fn existing_journal(db_dir: Option<&Path>) -> Option<Result<Journal, String>> {
    let dir = db_dir?;
    let path = dir.join(JOURNAL_FILE);
    match fs::symlink_metadata(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => Some(Err(format!("读取恢复日志失败: {e}"))),
        Ok(_) => Some(Journal::read(&path).map_err(|e| e.message)),
    }
}

fn rollback_incomplete_pending_journal() -> StorageError {
    StorageError::Invalid(format!(
        "{ERR_ROLLBACK_INCOMPLETE}: 存在未收敛的恢复日志，请先启动恢复"
    ))
}

fn unresolved_rules_done_referencing_staging(db_dir: Option<&Path>, staging: &Path) -> bool {
    let Some(dir) = db_dir else {
        return false;
    };
    let path = dir.join(JOURNAL_FILE);
    match fs::symlink_metadata(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(_) => true,
        Ok(_) => match Journal::read(&path) {
            Err(_) => true,
            Ok(journal) => {
                journal.mode == JournalMode::RulesOnly
                    && journal.rules_only_phase == RulesOnlyPhase::RulesDone
                    && journal
                        .staged_prefs
                        .as_deref()
                        .is_some_and(|prefs| Path::new(prefs).starts_with(staging))
            }
        },
    }
}

fn db_dir_from_connection(conn: &Connection) -> Option<PathBuf> {
    let mut stmt = conn.prepare("PRAGMA database_list").ok()?;
    let mut rows = stmt.query([]).ok()?;
    while let Some(row) = rows.next().ok()? {
        let name: String = row.get(1).ok()?;
        if name != "main" {
            continue;
        }
        let file: String = row.get(2).ok()?;
        if !file.is_empty() {
            return PathBuf::from(file).parent().map(Path::to_path_buf);
        }
    }
    None
}

// ---------------------------------------------------------------------------
// 预览
// ---------------------------------------------------------------------------

/// 预检 v5 `.rstar`：完整验包、解出 DB/照片/规则/prefs 到私有暂存、只读校验并签发票据。
///
/// 失败删除暂存，不触碰活库；`rules_root=None` 时规则域仍可预览但提交会要求重检。
#[allow(clippy::too_many_arguments)]
pub fn inspect_v5_bundle(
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
    let source_digest = restore_bundle::file_digest(bundle)?;
    let staging = restore_bundle::unique_dir(staging_root, "rstar-v5-inspect")?;
    let result = inspect_v5_inner(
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

fn inspect_v5_inner(
    bundle: &Path,
    password: Option<&str>,
    staging: &Path,
    source_digest: String,
    target: Option<&Connection>,
    rules_root: Option<&Path>,
    now_ms: i64,
) -> Result<RestorePreview, StorageError> {
    let manifest = backup_v5::verify_v5_package(bundle, password)?;
    let staged_db = staging.join("db.sqlite");
    backup_v5::extract_v5_database_verified(bundle, password, &staged_db, &manifest)?;
    let summary = backup_v5::verify_v5_ledger_snapshot(&staged_db, &manifest)?;
    let photos = backup_v5::extract_v5_photos_verified(
        bundle,
        password,
        &staging.join("photos"),
        &manifest,
    )?;
    if manifest.photos_mode == V5PhotosMode::Embedded && photos != manifest.photos {
        return Err(v5_invalid("invalid_manifest", "照片清单不一致"));
    }
    if manifest.rules.is_some() {
        backup_v5::extract_v5_rules_verified(bundle, password, &staging.join("rules"), &manifest)?;
    }
    let prefs = if manifest.settings.is_some() {
        Some(backup_v5::read_v5_prefs_verified(
            bundle, password, &manifest,
        )?)
    } else {
        None
    };
    let (staged_prefs, prefs_digest) = match prefs {
        Some(prefs) => {
            let bytes = config_domain::serialize_settings_prefs(&prefs)?;
            let path = staging.join("prefs.json");
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&path)?;
            file.write_all(&bytes)?;
            file.flush()?;
            file.sync_all()?;
            drop(file);
            let digest = format!("{:x}", Sha256::digest(&bytes));
            (Some(path), Some(digest))
        }
        None => (None, None),
    };
    let db_digest = restore_bundle::file_digest(&staged_db)?;
    let current_book_id = read_current_book_id(&staged_db)?;
    let schema_version = summary.schema_version;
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
            Some(conn) => (
                true,
                conn.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
                    r.get::<_, i64>(0)
                })?,
                conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get::<_, i64>(0))?,
                Some(restore_bundle::target_digests(conn)?.0),
                Some(restore_bundle::target_digests(conn)?.1),
            ),
            None => (false, 0, 0, None, None),
        };
    let rules_present = manifest.rules.is_some();
    let target_rules_fingerprint = match (rules_present, rules_root) {
        (true, Some(root)) => Some(rules_target_fingerprint(root)?),
        _ => None,
    };
    let mut warnings = Vec::new();
    if schema_version < i64::from(crate::migrate::SCHEMA_VERSION) {
        warnings.push(format!(
            "包内 schema v{schema_version}，恢复时会迁移到 v{}",
            crate::migrate::SCHEMA_VERSION
        ));
    }
    if manifest.photos_mode == V5PhotosMode::Embedded && manifest.photos.is_empty() {
        warnings.push("包内没有内嵌照片：恢复后现有照片代将被空代替换".into());
    }
    let schema_i32 = i32::try_from(schema_version).unwrap_or(0);
    let preview_digest = restore_bundle::preview_digest_for(
        "rstar_restore",
        &db_digest,
        schema_i32,
        &logical_state_digest,
        &expected_deleted_ids,
    );
    let confirm_token = if migration_required {
        Some(restore_bundle::confirm_token_for(
            "rstar_restore",
            &db_digest,
            schema_i32,
            &logical_state_digest,
            &expected_deleted_ids,
            target_fp.as_deref().unwrap_or(""),
            target_digest.as_deref().unwrap_or(""),
        ))
    } else {
        None
    };
    let ticket = format!(
        "v5{}",
        restore_bundle::new_ticket_id(&source_digest, &db_digest, now_ms)
    );
    let rule_override_present = manifest
        .rules
        .as_ref()
        .and_then(|r| r.override_file.as_ref())
        .is_some();
    let rule_subscription_count = manifest
        .rules
        .as_ref()
        .map(|r| r.subscriptions.len())
        .unwrap_or(0);
    let external_staging_dir = if manifest.photos_mode == V5PhotosMode::ExternalSync {
        Some(staging.to_string_lossy().to_string())
    } else {
        None
    };
    let preview = RestorePreview {
        ticket: ticket.clone(),
        source_digest,
        created_ms: manifest.created_ms,
        schema_version: summary.schema_version,
        detail_count: summary.detail_count,
        amount_sum_cents: summary.amount_sum_cents,
        photo_count: manifest.photos.len(),
        encrypted: manifest.encrypted,
        book_count: summary.book_count,
        current_book_id,
        target_exists,
        target_detail_count,
        target_book_count,
        warnings,
        migration_required,
        migration_preview,
        confirm_token: confirm_token.clone(),
        target_digest: target_digest.clone(),
        format_version: 5,
        rules_in_backup: rules_present,
        rule_override_present,
        rule_subscription_count,
        rules_restore_mode: if rules_present {
            RuleRestoreMode::Replace
        } else {
            RuleRestoreMode::KeepLocalLegacy
        },
        domains: manifest.domains.clone(),
        photos_mode: manifest.photos_mode,
        photo_scope: manifest.photo_scope,
        photo_manifest_version: manifest.photo_manifest_version,
        photo_key_set_sha256: manifest.photo_key_set_sha256.clone(),
        device_name: manifest.device_name.clone(),
        install_id: manifest.install_id.clone(),
        external_staging_dir,
        domain_selection_supported: true,
        external_photo_manifest_required: manifest.photos_mode == V5PhotosMode::ExternalSync,
    };
    let db_dir = target.and_then(db_dir_from_connection);
    let mut map = v5_tickets();
    let m = map.get_or_insert_with(HashMap::new);
    m.retain(|_, v| v.staging.exists());
    m.insert(
        ticket,
        V5TicketEntry {
            staging: staging.to_path_buf(),
            db_dir,
            manifest,
            db_digest,
            staged_prefs,
            prefs_digest,
            target_fingerprint: target_fp,
            target_digest,
            expires_ms: now_ms + TICKET_TTL_MS,
            migration_required,
            source_schema_version: schema_i32,
            logical_state_digest,
            expected_deleted_ids,
            preview_digest,
            confirm_token,
            migration_confirmed: false,
            target_rules_fingerprint,
            external_state: None,
        },
    );
    Ok(preview)
}

fn read_current_book_id(db_path: &Path) -> Result<i64, StorageError> {
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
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
    Ok(valid
        .or_else(|| {
            conn.query_row(
                "SELECT id FROM books WHERE deleted = 0 ORDER BY sort, id LIMIT 1",
                [],
                |r| r.get(0),
            )
            .ok()
        })
        .unwrap_or(1))
}

// ---------------------------------------------------------------------------
// 票据查询/确认/取消/选域校验
// ---------------------------------------------------------------------------

pub(crate) fn has_v5_ticket(ticket: &str) -> bool {
    v5_tickets()
        .as_ref()
        .is_some_and(|m| m.contains_key(ticket))
}

pub(crate) fn cancel_v5_ticket(ticket: &str) -> Result<(), StorageError> {
    let _guard = lock_restore();
    let Some(entry) = v5_tickets().as_ref().and_then(|m| m.get(ticket)).cloned() else {
        return Err(v5_invalid(
            ERR_RESTORE_TICKET_INVALID,
            "恢复票据不存在或已失效",
        ));
    };
    if unresolved_rules_done_referencing_staging(entry.db_dir.as_deref(), &entry.staging) {
        return Err(v5_invalid(
            ERR_ROLLBACK_INCOMPLETE,
            "存在未收敛的恢复日志，请先启动恢复",
        ));
    }
    if let Some(map) = v5_tickets().as_mut() {
        map.remove(ticket);
    }
    let _ = fs::remove_dir_all(&entry.staging);
    Ok(())
}

pub(crate) fn confirm_v5_restore_locked(
    ticket: &str,
    confirm_token: &str,
) -> Result<(), StorageError> {
    let entry = lookup_v5_ticket(ticket)?;
    if !entry.migration_required {
        return Ok(());
    }
    let recomputed_preview = restore_bundle::preview_digest_for(
        "rstar_restore",
        &entry.db_digest,
        entry.source_schema_version,
        &entry.logical_state_digest,
        &entry.expected_deleted_ids,
    );
    if recomputed_preview != entry.preview_digest {
        if unresolved_rules_done_referencing_staging(entry.db_dir.as_deref(), &entry.staging) {
            return Err(v5_invalid(
                ERR_ROLLBACK_INCOMPLETE,
                "存在未收敛的恢复日志，请先启动恢复",
            ));
        }
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return Err(preview_changed());
    }
    let token_ok = entry
        .confirm_token
        .as_deref()
        .map(|expected| expected == confirm_token)
        .unwrap_or(false);
    if !token_ok {
        return Err(restore_bundle::confirmation_required("确认令牌无效"));
    }
    let staged_db = entry.staging.join("db.sqlite");
    if !staged_db.is_file() || restore_bundle::file_digest(&staged_db)? != entry.db_digest {
        if unresolved_rules_done_referencing_staging(entry.db_dir.as_deref(), &entry.staging) {
            return Err(v5_invalid(
                ERR_ROLLBACK_INCOMPLETE,
                "存在未收敛的恢复日志，请先启动恢复",
            ));
        }
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return Err(preview_changed());
    }
    if let Some(map) = v5_tickets().as_mut() {
        if let Some(e) = map.get_mut(ticket) {
            e.migration_confirmed = true;
        }
    }
    Ok(())
}

pub(crate) fn ticket_rules_swap_v5_locked(ticket: &str, now_ms: i64) -> Result<bool, StorageError> {
    let entry = lookup_v5_ticket(ticket)?;
    if let Some(err) = expired_error(ticket, &entry, now_ms) {
        return Err(err);
    }
    Ok(entry.manifest.rules.is_some())
}

fn normalize_selection(
    requested: &[V5Domain],
    manifest: &V5Manifest,
) -> Result<Vec<V5Domain>, StorageError> {
    let selected: Vec<V5Domain> = V5Domain::ALL
        .iter()
        .copied()
        .filter(|domain| requested.contains(domain))
        .collect();
    if selected.is_empty() {
        return Err(v5_invalid(
            ERR_INVALID_DOMAIN_SELECTION,
            "必须至少选择一个恢复域",
        ));
    }
    if selected.iter().any(|d| !manifest.domains.contains(d)) {
        return Err(v5_invalid(
            ERR_INVALID_DOMAIN_SELECTION,
            "所选域不在包内 domains",
        ));
    }
    if selected.contains(&V5Domain::Photos) && !selected.contains(&V5Domain::Ledger) {
        return Err(v5_invalid(
            ERR_INVALID_DOMAIN_SELECTION,
            "选择 photos 必须同时选择 ledger",
        ));
    }
    if selected.contains(&V5Domain::Settings) && manifest.settings.is_none() {
        return Err(v5_invalid(
            ERR_INVALID_DOMAIN_SELECTION,
            "包内不含 settings 域",
        ));
    }
    if selected.contains(&V5Domain::Rules) && manifest.rules.is_none() {
        return Err(v5_invalid(
            ERR_INVALID_DOMAIN_SELECTION,
            "包内不含 rules 域",
        ));
    }
    Ok(selected)
}

fn rules_entries_from_manifest(
    manifest: &V5Manifest,
) -> (
    Option<backup_package::RuleFileEntry>,
    Vec<backup_package::RuleFileEntry>,
) {
    let Some(rules) = manifest.rules.as_ref() else {
        return (None, Vec::new());
    };
    let convert = |entry: &backup_v5::V5FileEntry| backup_package::RuleFileEntry {
        entry: entry.path.clone(),
        size: entry.size,
        sha256: entry.sha256.clone(),
    };
    let override_entry = rules.override_file.as_ref().map(convert);
    let subs = rules.subscriptions.iter().map(convert).collect();
    (override_entry, subs)
}

fn load_staged_prefs_for_commit(
    entry: &V5TicketEntry,
) -> Result<BTreeMap<String, String>, StorageError> {
    let Some(path) = entry.staged_prefs.as_ref() else {
        return Err(preview_changed());
    };
    let meta = fs::symlink_metadata(path).map_err(|_| preview_changed())?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(preview_changed());
    }
    let bytes = fs::read(path).map_err(|_| preview_changed())?;
    let digest = format!("{:x}", Sha256::digest(&bytes));
    if Some(digest.as_str()) != entry.prefs_digest.as_deref() {
        return Err(preview_changed());
    }
    config_domain::parse_settings_prefs_bytes(&bytes)
}

// ---------------------------------------------------------------------------
// 提交入口
// ---------------------------------------------------------------------------

/// 提交 v5 选域恢复（桥层 `commit_rstar_restore_selected` 的 storage 内核）。
#[allow(clippy::too_many_arguments)]
pub fn commit_restore_selected<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    safety_dir: &Path,
    ticket: &str,
    now_ms: i64,
    domains: &[V5Domain],
    allow_missing_photos: bool,
    confirm_token: Option<&str>,
    reopen: F,
) -> V5RestoreAttempt
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let _guard = lock_restore();
    commit_v5_inner(
        slot,
        db_path,
        photo_root,
        rules_root,
        safety_dir,
        ticket,
        now_ms,
        domains,
        allow_missing_photos,
        confirm_token,
        &reopen,
        None,
    )
}

/// 旧 `commit_restore` 对 v5 票据的分派：默认全选（allow_missing=false，用已确认票据态）。
#[allow(clippy::too_many_arguments)]
pub(crate) fn commit_restore_default_locked<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    safety_dir: &Path,
    ticket: &str,
    now_ms: i64,
    reopen: &F,
) -> RestoreAttempt
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let entry = match lookup_v5_ticket(ticket) {
        Ok(entry) => entry,
        Err(e) => {
            return RestoreAttempt {
                result: Err(e),
                rules_outcome: RulesRestoreOutcome::NotApplicable,
            }
        }
    };
    let domains = entry.manifest.domains.clone();
    let attempt = commit_v5_inner(
        slot, db_path, photo_root, rules_root, safety_dir, ticket, now_ms, &domains, false, None,
        reopen, None,
    );
    map_attempt_to_old(attempt)
}

fn map_attempt_to_old(attempt: V5RestoreAttempt) -> RestoreAttempt {
    match attempt.result {
        Ok(outcome) => RestoreAttempt {
            result: Ok(RestoreOutcome {
                safety_copy: outcome.safety_copy,
                safety_photos: outcome.safety_photos,
                photos_generation: if outcome.ledger_restored {
                    Some(outcome.photos_generation).filter(|s| !s.is_empty())
                } else {
                    None
                },
                replaced: outcome.replaced,
                rules_safety_copy: outcome.rules_safety_copy,
                format_version: outcome.format_version,
                rules_in_backup: outcome.rules_in_backup,
                rule_override_present: outcome.rule_override_present,
                rule_subscription_count: outcome.rule_subscription_count,
            }),
            rules_outcome: attempt.rules_outcome,
        },
        Err(e) => RestoreAttempt {
            result: Err(e),
            rules_outcome: attempt.rules_outcome,
        },
    }
}

#[allow(clippy::too_many_arguments)]
fn commit_v5_inner<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    safety_dir: &Path,
    ticket: &str,
    now_ms: i64,
    requested: &[V5Domain],
    allow_missing_photos: bool,
    confirm_token: Option<&str>,
    reopen: &F,
    crash_at: Option<V5FailPoint>,
) -> V5RestoreAttempt
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let mut entry = match lookup_v5_ticket(ticket) {
        Ok(entry) => entry,
        Err(e) => return attempt_err(e, RulesRestoreOutcome::NotApplicable),
    };
    let db_dir = db_path.parent();
    if let Some(dir) = db_dir {
        entry.db_dir = Some(dir.to_path_buf());
        if let Some(map) = v5_tickets().as_mut() {
            if let Some(current) = map.get_mut(ticket) {
                current.db_dir = Some(dir.to_path_buf());
            }
        }
    }
    if let Some(err) = expired_error(ticket, &entry, now_ms) {
        let outcome = if err.to_string().contains(ERR_ROLLBACK_INCOMPLETE) {
            RulesRestoreOutcome::RollbackIncomplete
        } else {
            RulesRestoreOutcome::NotApplicable
        };
        return attempt_err(err, outcome);
    }
    let selected = match normalize_selection(requested, &entry.manifest) {
        Ok(selected) => selected,
        Err(e) => {
            if journal_present_at(db_dir) {
                return attempt_err(
                    StorageError::Invalid(format!(
                        "{ERR_ROLLBACK_INCOMPLETE}: 存在未收敛的恢复日志，请先启动恢复"
                    )),
                    RulesRestoreOutcome::RollbackIncomplete,
                );
            }
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, RulesRestoreOutcome::NotApplicable);
        }
    };
    let has_ledger = selected.contains(&V5Domain::Ledger);
    let has_settings = selected.contains(&V5Domain::Settings);
    let has_rules = selected.contains(&V5Domain::Rules);
    let has_photos = selected.contains(&V5Domain::Photos);
    let settings_rules_only = has_rules && has_settings && !has_ledger && !has_photos;
    // 未收敛的恢复日志是全局状态：除同票同选域的 rules_done 前滚续作外，
    // 任何提交都必须先做启动恢复，不能在既有 journal 上覆盖或清理票据暂存。
    if let Some(existing) = existing_journal(db_dir) {
        match existing {
            Ok(journal) if settings_rules_only && is_resumable_rules_done(&journal, ticket) => {
                let Some(root) = rules_root else {
                    return attempt_err(
                        StorageError::Invalid(format!(
                            "{ERR_ROLLBACK_INCOMPLETE}: 存在未收敛的恢复日志，恢复规则需要 rules_root"
                        )),
                        RulesRestoreOutcome::RollbackIncomplete,
                    );
                };
                return rules_only_commit(
                    slot, db_path, root, safety_dir, ticket, &entry, None, &selected, now_ms,
                    crash_at,
                );
            }
            Ok(_) => {
                return attempt_err(
                    StorageError::Invalid(format!(
                        "{ERR_ROLLBACK_INCOMPLETE}: 存在未收敛的恢复日志，请先启动恢复"
                    )),
                    RulesRestoreOutcome::RollbackIncomplete,
                );
            }
            Err(message) => {
                return attempt_err(
                    StorageError::Invalid(format!(
                        "{ERR_ROLLBACK_INCOMPLETE}: 存在不可解析的恢复日志: {message}"
                    )),
                    RulesRestoreOutcome::RollbackIncomplete,
                );
            }
        }
    }
    let staged_db = entry.staging.join("db.sqlite");
    if !staged_db.is_file()
        || restore_bundle::file_digest(&staged_db).ok().as_deref() != Some(entry.db_digest.as_str())
    {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(preview_changed(), RulesRestoreOutcome::NotApplicable);
    }
    let (current_fp, current_digest) = match current_target_digests(slot.as_ref(), db_path) {
        Ok(value) => value,
        Err(e) => return attempt_err(e, RulesRestoreOutcome::NotApplicable),
    };
    if current_fp != entry.target_fingerprint || current_digest != entry.target_digest {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(preview_changed(), RulesRestoreOutcome::NotApplicable);
    }
    let pre_outcome = if has_rules {
        RulesRestoreOutcome::NotChanged
    } else {
        RulesRestoreOutcome::NotApplicable
    };
    if has_rules {
        let Some(root) = rules_root else {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(
                StorageError::Invalid("rules_root_required: 恢复规则需要 rules_root".into()),
                RulesRestoreOutcome::NotChanged,
            );
        };
        let current = match rules_target_fingerprint(root) {
            Ok(fp) => fp,
            Err(e) => {
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(e, RulesRestoreOutcome::NotChanged);
            }
        };
        if entry.target_rules_fingerprint.as_deref() != Some(current.as_str()) {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(
                rules_err(
                    "rules_target_changed",
                    "预检后目标规则已变化，请重新预检并确认",
                ),
                RulesRestoreOutcome::NotChanged,
            );
        }
    }
    let prefs = if has_settings {
        match load_staged_prefs_for_commit(&entry) {
            Ok(prefs) => Some(prefs),
            Err(e) => {
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(e, pre_outcome);
            }
        }
    } else {
        None
    };
    let mut missing_keys: Vec<String> = Vec::new();
    let mut external_present: Vec<ExternalPresentKey> = Vec::new();
    if has_ledger {
        if entry.migration_required && !entry.migration_confirmed {
            let token_ok = confirm_token
                .map(|token| entry.confirm_token.as_deref() == Some(token))
                .unwrap_or(false);
            if !token_ok {
                return attempt_err(
                    restore_bundle::confirmation_required("恢复包含待迁移旧库，需先确认迁移预览"),
                    pre_outcome,
                );
            }
            if let Some(map) = v5_tickets().as_mut() {
                if let Some(e) = map.get_mut(ticket) {
                    e.migration_confirmed = true;
                }
            }
        }
        let precheck = (|| -> Result<(), StorageError> {
            let conn = Connection::open_with_flags(&staged_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            if !has_photos {
                let details_only = entry.manifest.photos_mode == V5PhotosMode::ExternalSync;
                missing_keys = photo_sync::missing_current_generation_photo_keys(
                    &conn,
                    photo_root,
                    details_only,
                )?;
            } else if entry.manifest.photos_mode == V5PhotosMode::ExternalSync {
                let validation = validate_external_staging(&entry.staging, None, &staged_db)?;
                external_present = validation.present;
                missing_keys = validation.missing;
            } else {
                let refs = photo_sync::backup_photo_keys(&conn)?;
                let manifest_keys: BTreeSet<&str> = entry
                    .manifest
                    .photos
                    .iter()
                    .map(|p| p.key.as_str())
                    .collect();
                for key in refs {
                    if !manifest_keys.contains(key.as_str()) {
                        missing_keys.push(key);
                    }
                }
                missing_keys.sort();
            }
            Ok(())
        })();
        if let Err(e) = precheck {
            return attempt_err(e, pre_outcome);
        }
        if has_photos
            && entry.manifest.photos_mode == V5PhotosMode::Embedded
            && !missing_keys.is_empty()
        {
            // embedded 包的清单必须覆盖账本全部引用键；allow_missing_photos 只用于
            // 未选 photos 保留 CURRENT 代或 external_sync 挂载，不适用于此完整性拒绝。
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(
                v5_invalid(
                    "invalid_manifest",
                    format!(
                        "embedded 照片清单缺少账本引用的 {} 个键",
                        missing_keys.len()
                    ),
                ),
                pre_outcome,
            );
        }
        if has_photos && entry.manifest.photos_mode == V5PhotosMode::Embedded {
            if let Err(e) = verify_staged_embedded_photos(&entry) {
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(e, pre_outcome);
            }
        }
        if !missing_keys.is_empty() && !allow_missing_photos {
            return attempt_err(photo_missing_error(&missing_keys), pre_outcome);
        }
    }
    if !has_ledger {
        if has_rules {
            let Some(root) = rules_root else {
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(
                    StorageError::Invalid("rules_root_required: 恢复规则需要 rules_root".into()),
                    RulesRestoreOutcome::NotChanged,
                );
            };
            return rules_only_commit(
                slot,
                db_path,
                root,
                safety_dir,
                ticket,
                &entry,
                prefs.as_ref(),
                &selected,
                now_ms,
                crash_at,
            );
        }
        let Some(prefs) = prefs.as_ref() else {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(
                v5_invalid(ERR_INVALID_DOMAIN_SELECTION, "未选择任何可恢复域"),
                RulesRestoreOutcome::NotApplicable,
            );
        };
        return settings_only_commit(slot.as_ref(), db_path, ticket, &entry, prefs, &selected);
    }
    ledger_commit(
        slot,
        db_path,
        photo_root,
        rules_root,
        safety_dir,
        ticket,
        &entry,
        &selected,
        prefs.as_ref(),
        missing_keys,
        external_present,
        now_ms,
        reopen,
        crash_at,
    )
}

// ---------------------------------------------------------------------------
// settings-only：单 SQLite 事务 upsert
// ---------------------------------------------------------------------------

fn settings_only_commit(
    slot: Option<&Connection>,
    db_path: &Path,
    ticket: &str,
    entry: &V5TicketEntry,
    prefs: &BTreeMap<String, String>,
    selected: &[V5Domain],
) -> V5RestoreAttempt {
    if journal_present_at(db_path.parent()) {
        return attempt_err(
            rollback_incomplete_pending_journal(),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    let apply = match slot {
        Some(conn) => config_domain::apply_settings_upsert(conn, prefs),
        None => {
            if !db_path.is_file() {
                return attempt_err(
                    StorageError::Invalid("settings_restore_no_target: 目标数据库不存在".into()),
                    RulesRestoreOutcome::NotApplicable,
                );
            }
            restore_bundle::apply_forward_settings(db_path, prefs)
        }
    };
    if let Err(e) = apply {
        return attempt_err(e, RulesRestoreOutcome::NotApplicable);
    }
    cleanup_ticket_and_staging(ticket, &entry.staging);
    attempt_ok(
        base_outcome(
            entry,
            selected,
            false,
            None,
            None,
            None,
            String::new(),
            Vec::new(),
            0,
            0,
        ),
        RulesRestoreOutcome::NotApplicable,
    )
}

#[allow(clippy::too_many_arguments)]
fn base_outcome(
    entry: &V5TicketEntry,
    selected: &[V5Domain],
    ledger_restored: bool,
    safety_copy: Option<PathBuf>,
    safety_photos: Option<PathBuf>,
    rules_safety_copy: Option<PathBuf>,
    photos_generation: String,
    missing_photo_keys: Vec<String>,
    epoch: i64,
    at_ms: i64,
) -> V5RestoreOutcome {
    let rules = entry.manifest.rules.as_ref();
    V5RestoreOutcome {
        safety_copy,
        safety_photos,
        rules_safety_copy,
        replaced: ledger_restored && entry.manifest.domains.contains(&V5Domain::Ledger),
        photos_generation,
        ledger_restored,
        settings_restored: selected.contains(&V5Domain::Settings),
        rules_restored: selected.contains(&V5Domain::Rules),
        photos_restored: selected.contains(&V5Domain::Photos),
        epoch,
        at_ms,
        missing_photo_keys,
        selected_domains: selected.to_vec(),
        format_version: 5,
        rules_in_backup: rules.is_some(),
        rule_override_present: rules.and_then(|r| r.override_file.as_ref()).is_some(),
        rule_subscription_count: rules.map(|r| r.subscriptions.len()).unwrap_or(0),
    }
}

// ---------------------------------------------------------------------------
// rules-only / settings+rules：journal v3 无换库规则日志
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn rules_only_commit(
    slot: &mut Option<Connection>,
    db_path: &Path,
    root: &Path,
    safety_dir: &Path,
    ticket: &str,
    entry: &V5TicketEntry,
    prefs: Option<&BTreeMap<String, String>>,
    selected: &[V5Domain],
    now_ms: i64,
    crash_at: Option<V5FailPoint>,
) -> V5RestoreAttempt {
    let Some(db_dir) = db_path.parent() else {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(
            StorageError::Invalid("主库路径缺少父目录".into()),
            RulesRestoreOutcome::NotChanged,
        );
    };
    let journal_path = db_dir.join(JOURNAL_FILE);
    let op_id = short(ticket);
    if journal_present_at(Some(db_dir)) {
        let journal = match Journal::read(&journal_path) {
            Ok(journal) => journal,
            Err(e) => {
                return attempt_err(
                    StorageError::Invalid(format!(
                        "{ERR_ROLLBACK_INCOMPLETE}: 存在不可解析的恢复日志: {}",
                        e.message
                    )),
                    RulesRestoreOutcome::RollbackIncomplete,
                );
            }
        };
        if is_settings_rules_only(selected) && is_resumable_rules_done(&journal, ticket) {
            return resume_rules_done_settings(
                slot,
                db_path,
                root,
                &journal_path,
                &journal,
                ticket,
                entry,
                selected,
                now_ms,
            );
        }
        return attempt_err(
            rollback_incomplete_pending_journal(),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    let (override_entry, subs_entries) = rules_entries_from_manifest(&entry.manifest);
    let prep = match restore_bundle::prepare_rules_restore(
        root,
        &entry.staging.join("rules"),
        override_entry.as_ref(),
        &subs_entries,
        &op_id,
        now_ms,
        safety_dir,
    ) {
        Ok(prep) => prep,
        Err(e) => {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, RulesRestoreOutcome::NotChanged);
        }
    };
    let mut journal = match Journal::rules_only(
        op_id.clone(),
        RulesOnlyPhase::Prepared,
        prep.rollback_name.clone(),
        None,
    ) {
        Ok(journal) => journal,
        Err(e) => {
            restore_bundle::cleanup_rules_prepared_dirs(&prep);
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, RulesRestoreOutcome::NotChanged);
        }
    };
    if let Err(e) = journal.write(&journal_path) {
        restore_bundle::cleanup_rules_prepared_dirs(&prep);
        let _ = fs::remove_file(&journal_path);
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(e, RulesRestoreOutcome::NotChanged);
    }
    if crash_at == Some(V5FailPoint::AfterPreparedJournal) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_PREPARED".into()),
            RulesRestoreOutcome::NotChanged,
        );
    }
    journal.rules_only_phase = RulesOnlyPhase::Installing;
    if let Err(e) = journal.write(&journal_path) {
        restore_bundle::cleanup_rules_prepared_dirs(&prep);
        let _ = fs::remove_file(&journal_path);
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(e, RulesRestoreOutcome::NotChanged);
    }
    if crash_at == Some(V5FailPoint::AfterInstallingJournal) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_INSTALLING".into()),
            RulesRestoreOutcome::NotChanged,
        );
    }
    if let Err(e) = restore_bundle::install_new_rules(
        root,
        &prep.new_dir,
        override_entry.as_ref(),
        &subs_entries,
        &prep.op_id,
    ) {
        return fail_after_rules_touched(
            root,
            &journal_path,
            &prep,
            ticket,
            &entry.staging,
            now_ms,
            e.to_string(),
        );
    }
    if crash_at == Some(V5FailPoint::AfterRulesInstalled) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_RULES_INSTALLED".into()),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    if let Some(prefs) = prefs {
        let (Some(staged_prefs), Some(prefs_digest)) =
            (entry.staged_prefs.as_ref(), entry.prefs_digest.as_deref())
        else {
            return fail_after_rules_touched(
                root,
                &journal_path,
                &prep,
                ticket,
                &entry.staging,
                now_ms,
                "staged prefs 缺失".into(),
            );
        };
        journal.rules_only_phase = RulesOnlyPhase::RulesDone;
        journal.settings_ticket = Some(ticket.to_string());
        journal.staged_prefs = staged_prefs.to_str().map(str::to_string);
        journal.staged_prefs_sha256 = Some(prefs_digest.to_string());
        if journal.staged_prefs.is_none() {
            return fail_after_rules_touched(
                root,
                &journal_path,
                &prep,
                ticket,
                &entry.staging,
                now_ms,
                "staged prefs 路径非 UTF-8".into(),
            );
        }
        if let Err(e) = journal.write(&journal_path) {
            return fail_after_rules_touched(
                root,
                &journal_path,
                &prep,
                ticket,
                &entry.staging,
                now_ms,
                format!("写 rules_done 日志失败: {e}"),
            );
        }
        if crash_at == Some(V5FailPoint::AfterRulesDone) {
            return attempt_err(
                StorageError::Invalid("TEST_CRASH_AFTER_RULES_DONE".into()),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
        let apply = apply_settings_with_slot(slot.as_ref(), db_path, prefs);
        if let Err(e) = apply {
            let _ = restore_bundle::write_rollback_incomplete_marker(root, &prep.op_id, now_ms);
            let _ = restore_bundle::remove_or_stale_watched_snapshot(root, &prep.op_id);
            return attempt_err(
                StorageError::Invalid(format!(
                    "{ERR_ROLLBACK_INCOMPLETE}: 设置写入失败，保持阻断待前滚/救援: {e}"
                )),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
        if crash_at == Some(V5FailPoint::AfterSettingsApplied) {
            return attempt_err(
                StorageError::Invalid("TEST_CRASH_AFTER_SETTINGS_APPLIED".into()),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
        journal.rules_only_phase = RulesOnlyPhase::Committed;
        if let Err(e) = journal.write(&journal_path) {
            let _ = restore_bundle::write_rollback_incomplete_marker(root, &prep.op_id, now_ms);
            let _ = restore_bundle::remove_or_stale_watched_snapshot(root, &prep.op_id);
            return attempt_err(
                StorageError::Invalid(format!(
                    "{ERR_ROLLBACK_INCOMPLETE}: 写提交日志失败，保持阻断待前滚: {e}"
                )),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
        if crash_at == Some(V5FailPoint::AfterCommittedJournal) {
            return attempt_err(
                StorageError::Invalid("TEST_CRASH_AFTER_COMMITTED".into()),
                RulesRestoreOutcome::Committed,
            );
        }
        if let Err(e) = restore_bundle::verify_live_and_clear_marker(root, &prep.op_id) {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, RulesRestoreOutcome::RollbackIncomplete);
        }
        restore_bundle::cleanup_rules_prepared_dirs(&prep);
        let _ = fs::remove_file(&journal_path);
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_ok(
            base_outcome(
                entry,
                selected,
                false,
                None,
                None,
                Some(prep.safety_copy.clone()),
                String::new(),
                Vec::new(),
                0,
                0,
            ),
            RulesRestoreOutcome::Committed,
        );
    }
    journal.rules_only_phase = RulesOnlyPhase::Committed;
    if let Err(e) = journal.write(&journal_path) {
        return fail_after_rules_touched(
            root,
            &journal_path,
            &prep,
            ticket,
            &entry.staging,
            now_ms,
            format!("写提交日志失败: {e}"),
        );
    }
    if crash_at == Some(V5FailPoint::AfterCommittedJournal) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_COMMITTED".into()),
            RulesRestoreOutcome::Committed,
        );
    }
    if let Err(e) = restore_bundle::verify_live_and_clear_marker(root, &prep.op_id) {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(e, RulesRestoreOutcome::RollbackIncomplete);
    }
    restore_bundle::cleanup_rules_prepared_dirs(&prep);
    let _ = fs::remove_file(&journal_path);
    cleanup_ticket_and_staging(ticket, &entry.staging);
    attempt_ok(
        base_outcome(
            entry,
            selected,
            false,
            None,
            None,
            Some(prep.safety_copy.clone()),
            String::new(),
            Vec::new(),
            0,
            0,
        ),
        RulesRestoreOutcome::Committed,
    )
}

fn apply_settings_with_slot(
    slot: Option<&Connection>,
    db_path: &Path,
    prefs: &BTreeMap<String, String>,
) -> Result<(), StorageError> {
    match slot {
        Some(conn) => config_domain::apply_settings_upsert(conn, prefs),
        None => {
            if !db_path.is_file() {
                return Err(StorageError::Invalid(
                    "settings_restore_no_target: 目标数据库不存在".into(),
                ));
            }
            restore_bundle::apply_forward_settings(db_path, prefs)
        }
    }
}

fn is_resumable_rules_done(journal: &Journal, ticket: &str) -> bool {
    journal.version == 3
        && journal.mode == JournalMode::RulesOnly
        && journal.op_id == short(ticket)
        && journal.settings_ticket.as_deref() == Some(ticket)
        && journal.rules_only_phase == RulesOnlyPhase::RulesDone
}

fn is_settings_rules_only(selected: &[V5Domain]) -> bool {
    selected.len() == 2
        && selected.contains(&V5Domain::Settings)
        && selected.contains(&V5Domain::Rules)
}

fn fail_after_rules_touched(
    root: &Path,
    journal_path: &Path,
    prep: &RulesPrepared,
    ticket: &str,
    staging: &Path,
    now_ms: i64,
    cause: String,
) -> V5RestoreAttempt {
    match restore_bundle::restore_rules_from_rollback(
        root,
        &prep.rollback_name,
        &prep.op_id,
        now_ms,
    ) {
        Ok(()) => {
            restore_bundle::cleanup_rules_prepared_dirs(prep);
            let _ = fs::remove_file(journal_path);
            cleanup_ticket_and_staging(ticket, staging);
            attempt_err(
                StorageError::Invalid(format!("{cause}；已回滚到恢复前规则")),
                RulesRestoreOutcome::RolledBack,
            )
        }
        Err(e) => {
            let _ = restore_bundle::write_rollback_incomplete_marker(root, &prep.op_id, now_ms);
            let _ = restore_bundle::remove_or_stale_watched_snapshot(root, &prep.op_id);
            cleanup_ticket_and_staging(ticket, staging);
            attempt_err(
                StorageError::Invalid(format!(
                    "{cause}；{ERR_ROLLBACK_INCOMPLETE}: 规则回滚失败，请使用安全副本救援并停止写入: {e}"
                )),
                RulesRestoreOutcome::RollbackIncomplete,
            )
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn resume_rules_done_settings(
    slot: &mut Option<Connection>,
    db_path: &Path,
    root: &Path,
    journal_path: &Path,
    journal: &Journal,
    ticket: &str,
    entry: &V5TicketEntry,
    selected: &[V5Domain],
    now_ms: i64,
) -> V5RestoreAttempt {
    if !is_settings_rules_only(selected) {
        return attempt_err(
            rollback_incomplete_pending_journal(),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    let (_, prefs) = match restore_bundle::validate_staged_prefs_file(journal) {
        Ok(value) => value,
        Err(e) => {
            let _ = restore_bundle::write_rollback_incomplete_marker(root, &journal.op_id, now_ms);
            let _ = restore_bundle::remove_or_stale_watched_snapshot(root, &journal.op_id);
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(
                StorageError::Invalid(format!(
                    "{ERR_ROLLBACK_INCOMPLETE}: staged prefs 不可用，保持阻断: {e}"
                )),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
    };
    if let Err(e) = apply_settings_with_slot(slot.as_ref(), db_path, &prefs) {
        let _ = restore_bundle::write_rollback_incomplete_marker(root, &journal.op_id, now_ms);
        let _ = restore_bundle::remove_or_stale_watched_snapshot(root, &journal.op_id);
        return attempt_err(
            StorageError::Invalid(format!(
                "{ERR_ROLLBACK_INCOMPLETE}: 设置重试前滚失败，保持阻断: {e}"
            )),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    let mut committed = journal.clone();
    committed.rules_only_phase = RulesOnlyPhase::Committed;
    if let Err(e) = committed.write(journal_path) {
        let _ = restore_bundle::write_rollback_incomplete_marker(root, &journal.op_id, now_ms);
        let _ = restore_bundle::remove_or_stale_watched_snapshot(root, &journal.op_id);
        return attempt_err(
            StorageError::Invalid(format!(
                "{ERR_ROLLBACK_INCOMPLETE}: 写提交日志失败，保持阻断: {e}"
            )),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    if let Err(e) = restore_bundle::verify_live_and_clear_marker(root, &journal.op_id) {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(e, RulesRestoreOutcome::RollbackIncomplete);
    }
    restore_bundle::cleanup_rules_staged(root, &journal.op_id);
    let _ = fs::remove_file(journal_path);
    remove_staged_prefs_file_best_effort(&committed);
    cleanup_ticket_and_staging(ticket, &entry.staging);
    attempt_ok(
        base_outcome(
            entry,
            selected,
            false,
            None,
            None,
            None,
            String::new(),
            Vec::new(),
            0,
            0,
        ),
        RulesRestoreOutcome::Committed,
    )
}

fn remove_staged_prefs_file_best_effort(journal: &Journal) {
    let Some(path_text) = journal.staged_prefs.as_deref() else {
        return;
    };
    let path = Path::new(path_text);
    if let Ok(meta) = fs::symlink_metadata(path) {
        if !meta.file_type().is_symlink() && meta.is_file() {
            let _ = fs::remove_file(path);
        }
    }
}

// ---------------------------------------------------------------------------
// ledger 提交（journal v3 换库模式，兼容 v2）
// ---------------------------------------------------------------------------

type LocalConfigs = (Vec<(String, String)>, BTreeMap<String, String>);

fn capture_local_configs(
    slot: Option<&Connection>,
    db_path: &Path,
) -> Result<LocalConfigs, StorageError> {
    if let Some(conn) = slot {
        return Ok((
            backup::capture_excluded_configs(conn)?,
            config_domain::capture_settings_prefs(conn)?,
        ));
    }
    if db_path.is_file() {
        let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let excluded = backup::capture_excluded_configs(&conn)?;
        let settings = config_domain::capture_settings_prefs(&conn)?;
        return Ok((excluded, settings));
    }
    Ok((Vec::new(), BTreeMap::new()))
}

fn cleanup_ledger_pre_swap(
    safety_copy: Option<&PathBuf>,
    safety_photos: Option<&PathBuf>,
    new_gen: Option<&PathBuf>,
    prepared_rules: Option<&RulesPrepared>,
    journal_path: &Path,
    remove_journal: bool,
) {
    if let Some(new_gen) = new_gen {
        let _ = fs::remove_dir_all(new_gen);
    }
    if let Some(prep) = prepared_rules {
        restore_bundle::cleanup_rules_prepared_dirs(prep);
    }
    if let Some(photos) = safety_photos {
        let _ = fs::remove_dir_all(photos);
    }
    if let Some(copy) = safety_copy {
        let _ = fs::remove_file(copy);
    }
    if remove_journal {
        let _ = fs::remove_file(journal_path);
    }
}

#[allow(clippy::too_many_arguments)]
fn ledger_commit<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    safety_dir: &Path,
    ticket: &str,
    entry: &V5TicketEntry,
    selected: &[V5Domain],
    prefs: Option<&BTreeMap<String, String>>,
    missing_keys: Vec<String>,
    external_present: Vec<ExternalPresentKey>,
    now_ms: i64,
    reopen: &F,
    crash_at: Option<V5FailPoint>,
) -> V5RestoreAttempt
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    if journal_present_at(db_path.parent()) {
        return attempt_err(
            rollback_incomplete_pending_journal(),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    let has_settings = selected.contains(&V5Domain::Settings);
    let has_rules = selected.contains(&V5Domain::Rules);
    let has_photos = selected.contains(&V5Domain::Photos);
    let pre_outcome = if has_rules {
        RulesRestoreOutcome::NotChanged
    } else {
        RulesRestoreOutcome::NotApplicable
    };
    let (local_excluded, local_settings) = match capture_local_configs(slot.as_ref(), db_path) {
        Ok(value) => value,
        Err(e) => {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, pre_outcome);
        }
    };
    let Some(db_dir) = db_path.parent() else {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(
            StorageError::Invalid("主库路径缺少父目录".into()),
            pre_outcome,
        );
    };
    let staged_db = entry.staging.join("db.sqlite");
    let op_id = short(ticket);
    let rollback = db_dir.join(format!(".ledger.db.rollback-{op_id}"));
    let journal_path = db_dir.join(JOURNAL_FILE);
    let new_gen_name = format!("gen-{}-{}", now_ms, op_id);
    if validate_gen_name(&new_gen_name).is_err() {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(StorageError::Invalid("照片代名非法".into()), pre_outcome);
    }
    let new_gen = photo_root.join(&new_gen_name);
    let old_gen = match restore_bundle::read_current(photo_root) {
        Ok(gen) => gen,
        Err(e) => {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, pre_outcome);
        }
    };
    if has_photos && new_gen.exists() {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(
            StorageError::Invalid("照片代目录已存在".into()),
            pre_outcome,
        );
    }
    let had_old_db = db_path.exists();
    let safety_copy = if slot.is_some() || had_old_db {
        let created = match slot.as_ref() {
            Some(conn) => backup::create_safety_copy(conn, safety_dir, now_ms),
            None => (|| -> Result<PathBuf, StorageError> {
                let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
                let path = backup::create_safety_copy(&conn, safety_dir, now_ms)?;
                drop(conn);
                Ok(path)
            })(),
        };
        match created {
            Ok(path) => Some(path),
            Err(e) => {
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(e, pre_outcome);
            }
        }
    } else {
        None
    };
    if let Some(copy) = safety_copy.as_ref() {
        if let Err(e) = backup::validate_snapshot(copy) {
            let _ = fs::remove_file(copy);
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, pre_outcome);
        }
    }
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
        restore_bundle::remove_sidecars(&staged_db);
        let result = (|| -> Result<(), StorageError> {
            let conn = Connection::open(&staged_db)?;
            crate::apply_pragmas(&conn, false)?;
            crate::migrate::migrate_candidate_with_expected(&conn, &expected)?;
            backup::validate_open_connection(&conn)?;
            Ok(())
        })();
        if let Err(e) = result {
            if let Some(path) = safety_copy.as_ref() {
                let _ = fs::remove_file(path);
            }
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, pre_outcome);
        }
    }
    let config_result = (|| -> Result<(), StorageError> {
        let conn = Connection::open(&staged_db)?;
        crate::apply_pragmas(&conn, false)?;
        backup::apply_local_v5_configs(
            &conn,
            &local_excluded,
            &local_settings,
            if has_settings { prefs } else { None },
        )?;
        backup::validate_open_connection(&conn)?;
        Ok(())
    })();
    if let Err(e) = config_result {
        if let Some(path) = safety_copy.as_ref() {
            let _ = fs::remove_file(path);
        }
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(e, pre_outcome);
    }
    restore_bundle::remove_sidecars(&staged_db);
    let mut safety_photos = None;
    if has_photos {
        if let Some(old) = old_gen.as_deref() {
            let dst = safety_dir.join(format!("rstar-before-restore-{now_ms}-photos"));
            if dst.exists() {
                if let Some(path) = safety_copy.as_ref() {
                    let _ = fs::remove_file(path);
                }
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(
                    StorageError::Invalid("照片安全副本目录已存在".into()),
                    pre_outcome,
                );
            }
            if let Err(e) = restore_bundle::copy_dir(&photo_root.join(old), &dst) {
                if let Some(path) = safety_copy.as_ref() {
                    let _ = fs::remove_file(path);
                }
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(e, pre_outcome);
            }
            safety_photos = Some(dst);
        }
    }
    let new_gen_cleanup_path = if has_photos {
        new_gen.clone()
    } else {
        entry.staging.join("__no_new_gen__")
    };
    if has_photos {
        let place = (|| -> Result<(), StorageError> {
            fs::create_dir_all(&new_gen)?;
            let dest_photos = new_gen.join("photos");
            if entry.manifest.photos_mode == V5PhotosMode::Embedded {
                fs::rename(entry.staging.join("photos"), &dest_photos)?;
            } else {
                fs::create_dir(&dest_photos)?;
                for item in &external_present {
                    let rel = backup_package::safe_photo_key(&item.key)
                        .map_err(|_| v5_invalid(ERR_INVALID_PHOTO_MANIFEST, "共享照片键非法"))?;
                    ensure_real_subdir(
                        &dest_photos,
                        rel.parent().unwrap_or_else(|| Path::new("")),
                    )?;
                    copy_photo_verified(
                        &entry.staging.join("photos").join(&rel),
                        &dest_photos.join(&rel),
                        item.size,
                        &item.sha256,
                    )?;
                }
                restore_bundle::sync_dir(&dest_photos);
            }
            restore_bundle::sync_dir(&new_gen);
            Ok(())
        })();
        if let Err(e) = place {
            let _ = fs::remove_dir_all(&new_gen);
            if let Some(photos) = safety_photos.as_ref() {
                let _ = fs::remove_dir_all(photos);
            }
            if let Some(path) = safety_copy.as_ref() {
                let _ = fs::remove_file(path);
            }
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, pre_outcome);
        }
    }
    let (rule_override, rule_subs) = rules_entries_from_manifest(&entry.manifest);
    let prepared_rules: Option<RulesPrepared> = if has_rules {
        let Some(root) = rules_root else {
            cleanup_ledger_pre_swap(
                safety_copy.as_ref(),
                safety_photos.as_ref(),
                has_photos.then_some(&new_gen),
                None,
                &journal_path,
                false,
            );
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(
                StorageError::Invalid("rules_root_required: 恢复规则需要 rules_root".into()),
                RulesRestoreOutcome::NotChanged,
            );
        };
        match restore_bundle::prepare_rules_restore(
            root,
            &entry.staging.join("rules"),
            rule_override.as_ref(),
            &rule_subs,
            &op_id,
            now_ms,
            safety_dir,
        ) {
            Ok(prep) => Some(prep),
            Err(e) => {
                cleanup_ledger_pre_swap(
                    safety_copy.as_ref(),
                    safety_photos.as_ref(),
                    has_photos.then_some(&new_gen),
                    None,
                    &journal_path,
                    false,
                );
                cleanup_ticket_and_staging(ticket, &entry.staging);
                return attempt_err(e, pre_outcome);
            }
        }
    } else {
        None
    };
    let mut journal = Journal::swap(
        op_id.clone(),
        rollback
            .file_name()
            .and_then(|n| n.to_str())
            .map(str::to_string)
            .unwrap_or_default(),
        if has_photos {
            Some(new_gen_name.clone())
        } else {
            old_gen.clone()
        },
        old_gen.clone(),
        safety_copy
            .as_ref()
            .and_then(|p| p.file_name())
            .and_then(|n| n.to_str())
            .map(str::to_string),
        has_rules,
        prepared_rules.as_ref().map(|p| p.rollback_name.clone()),
    );
    if let Err(e) = journal.write(&journal_path) {
        cleanup_ledger_pre_swap(
            safety_copy.as_ref(),
            safety_photos.as_ref(),
            has_photos.then_some(&new_gen),
            prepared_rules.as_ref(),
            &journal_path,
            false,
        );
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return attempt_err(e, pre_outcome);
    }
    if crash_at == Some(V5FailPoint::AfterPreparedJournal) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_PREPARED".into()),
            pre_outcome,
        );
    }
    let epoch = match photo_sync::bump_db_epoch(db_path, "rstar_restore", now_ms) {
        Ok(epoch) => epoch,
        Err(e) => {
            cleanup_ledger_pre_swap(
                safety_copy.as_ref(),
                safety_photos.as_ref(),
                has_photos.then_some(&new_gen),
                prepared_rules.as_ref(),
                &journal_path,
                true,
            );
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, pre_outcome);
        }
    };
    if slot.is_some() {
        *slot = None;
    }
    restore_bundle::remove_sidecars(db_path);
    if had_old_db {
        if let Err(e) = fs::rename(db_path, &rollback) {
            restore_bundle::cleanup_prepared(
                photo_root,
                &new_gen_cleanup_path,
                &journal_path,
                &entry.staging,
                true,
            );
            if let Some(prep) = prepared_rules.as_ref() {
                restore_bundle::cleanup_rules_prepared_dirs(prep);
            }
            restore_connection(slot, db_path, reopen);
            forget_ticket(ticket);
            return attempt_err(
                StorageError::Invalid(format!("准备替换主库失败: {e}")),
                pre_outcome,
            );
        }
    }
    let staged_db = entry.staging.join("db.sqlite");
    if let Err(e) = fs::rename(&staged_db, db_path) {
        if had_old_db {
            let _ = fs::rename(&rollback, db_path);
        }
        restore_bundle::cleanup_prepared(
            photo_root,
            &new_gen_cleanup_path,
            &journal_path,
            &entry.staging,
            true,
        );
        if let Some(prep) = prepared_rules.as_ref() {
            restore_bundle::cleanup_rules_prepared_dirs(prep);
        }
        restore_connection(slot, db_path, reopen);
        forget_ticket(ticket);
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
            *slot = Some(conn);
        }
        Err(e) => {
            let _ = fs::remove_file(db_path);
            if had_old_db {
                let _ = fs::rename(&rollback, db_path);
            }
            restore_bundle::cleanup_prepared(
                photo_root,
                &new_gen_cleanup_path,
                &journal_path,
                &entry.staging,
                true,
            );
            if let Some(prep) = prepared_rules.as_ref() {
                restore_bundle::cleanup_rules_prepared_dirs(prep);
            }
            restore_connection(slot, db_path, reopen);
            forget_ticket(ticket);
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
            &new_gen_cleanup_path,
            old_gen.as_deref(),
            &journal_path,
            &entry.staging,
            reopen,
            format!("写恢复日志失败: {e}"),
        );
        if let Some(prep) = prepared_rules.as_ref() {
            restore_bundle::cleanup_rules_prepared_dirs(prep);
        }
        forget_ticket(ticket);
        return attempt_err(cause, pre_outcome);
    }
    if crash_at == Some(V5FailPoint::AfterDbSwapped) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_DB_SWAPPED".into()),
            pre_outcome,
        );
    }
    if has_photos {
        if let Err(e) = write_current(photo_root, &new_gen_name) {
            let cause = rollback_swapped(
                slot,
                db_path,
                photo_root,
                &rollback,
                &new_gen_cleanup_path,
                old_gen.as_deref(),
                &journal_path,
                &entry.staging,
                reopen,
                format!("切换照片代失败: {e}"),
            );
            if let Some(prep) = prepared_rules.as_ref() {
                restore_bundle::cleanup_rules_prepared_dirs(prep);
            }
            forget_ticket(ticket);
            return attempt_err(cause, pre_outcome);
        }
    }
    if let Some(prep) = prepared_rules.as_ref() {
        journal.rules_phase = RulesPhase::InstallingNew;
        if let Err(e) = journal.write(&journal_path) {
            let cause = rollback_swapped(
                slot,
                db_path,
                photo_root,
                &rollback,
                &new_gen_cleanup_path,
                old_gen.as_deref(),
                &journal_path,
                &entry.staging,
                reopen,
                format!("写规则安装阶段日志失败: {e}"),
            );
            restore_bundle::cleanup_rules_prepared_dirs(prep);
            forget_ticket(ticket);
            return attempt_err(cause, pre_outcome);
        }
        if let Err(e) = restore_bundle::install_new_rules(
            &prep.rules_root,
            &prep.new_dir,
            rule_override.as_ref(),
            &rule_subs,
            &prep.op_id,
        ) {
            let (cause, outcome) = rollback_after_rules_touched(
                slot,
                db_path,
                photo_root,
                &rollback,
                &new_gen_cleanup_path,
                old_gen.as_deref(),
                &journal_path,
                &entry.staging,
                reopen,
                prep,
                e.to_string(),
                now_ms,
            );
            forget_ticket(ticket);
            return attempt_err(cause, outcome);
        }
        if crash_at == Some(V5FailPoint::AfterRulesInstalled) {
            return attempt_err(
                StorageError::Invalid("TEST_CRASH_AFTER_RULES_INSTALLED".into()),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
    }
    journal.phase = Phase::Committed;
    if has_rules {
        journal.rules_phase = RulesPhase::Committed;
    }
    if let Err(e) = journal.write(&journal_path) {
        if let Some(prep) = prepared_rules.as_ref() {
            let (cause, outcome) = rollback_after_rules_touched(
                slot,
                db_path,
                photo_root,
                &rollback,
                &new_gen_cleanup_path,
                old_gen.as_deref(),
                &journal_path,
                &entry.staging,
                reopen,
                prep,
                format!("写提交标记失败: {e}"),
                now_ms,
            );
            forget_ticket(ticket);
            return attempt_err(cause, outcome);
        }
        let cause = rollback_swapped(
            slot,
            db_path,
            photo_root,
            &rollback,
            &new_gen_cleanup_path,
            old_gen.as_deref(),
            &journal_path,
            &entry.staging,
            reopen,
            format!("写提交标记失败: {e}"),
        );
        forget_ticket(ticket);
        return attempt_err(cause, pre_outcome);
    }
    if crash_at == Some(V5FailPoint::AfterCommittedJournal) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_COMMITTED".into()),
            if has_rules {
                RulesRestoreOutcome::Committed
            } else {
                pre_outcome
            },
        );
    }
    if let Some(prep) = prepared_rules.as_ref() {
        if let Err(e) = restore_bundle::verify_live_and_clear_marker(&prep.rules_root, &op_id) {
            cleanup_ticket_and_staging(ticket, &entry.staging);
            return attempt_err(e, RulesRestoreOutcome::RollbackIncomplete);
        }
    }
    if has_photos {
        if let Some(old) = old_gen.as_deref() {
            if old != new_gen_name {
                let _ = fs::remove_dir_all(photo_root.join(old));
            }
        }
    }
    let _ = fs::remove_file(&rollback);
    restore_bundle::remove_sidecars(&rollback);
    let _ = fs::remove_file(&journal_path);
    let rules_safety_copy = prepared_rules.as_ref().map(|p| p.safety_copy.clone());
    if let Some(prep) = prepared_rules.as_ref() {
        restore_bundle::cleanup_rules_prepared_dirs(prep);
    }
    cleanup_ticket_and_staging(ticket, &entry.staging);
    let photos_generation = if has_photos {
        new_gen_name
    } else {
        old_gen.unwrap_or_default()
    };
    attempt_ok(
        V5RestoreOutcome {
            replaced: had_old_db,
            ..base_outcome(
                entry,
                selected,
                true,
                safety_copy,
                safety_photos,
                rules_safety_copy,
                photos_generation,
                missing_keys,
                epoch,
                now_ms,
            )
        },
        if has_rules {
            RulesRestoreOutcome::Committed
        } else {
            RulesRestoreOutcome::NotApplicable
        },
    )
}

fn ensure_real_subdir(root: &Path, rel: &Path) -> Result<(), StorageError> {
    let mut cur = root.to_path_buf();
    for component in rel.components() {
        let Component::Normal(part) = component else {
            return Err(v5_invalid(ERR_INVALID_PHOTO_MANIFEST, "共享照片键路径非法"));
        };
        cur.push(part);
        match fs::symlink_metadata(&cur) {
            Ok(meta) if meta.file_type().is_symlink() || !meta.is_dir() => {
                return Err(v5_invalid(
                    ERR_INVALID_PHOTO_MANIFEST,
                    "照片代父路径不是真实目录",
                ));
            }
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                fs::create_dir(&cur)?;
            }
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}

fn verify_staged_embedded_photos(entry: &V5TicketEntry) -> Result<(), StorageError> {
    let photos_dir = entry.staging.join("photos");
    for photo in &entry.manifest.photos {
        let rel = backup_package::safe_photo_key(&photo.key).map_err(|_| preview_changed())?;
        let path = photos_dir.join(&rel);
        let meta = fs::symlink_metadata(&path).map_err(|_| preview_changed())?;
        if meta.file_type().is_symlink() || !meta.is_file() || meta.len() != photo.size {
            return Err(preview_changed());
        }
        let sha = photo_sync::hash_file(&path)?;
        if sha != photo.sha256 {
            return Err(preview_changed());
        }
    }
    Ok(())
}

fn copy_photo_verified(
    src: &Path,
    dst: &Path,
    expected_size: u64,
    expected_sha: &str,
) -> Result<(), StorageError> {
    let meta = fs::symlink_metadata(src)
        .map_err(|_| v5_invalid("checksum_mismatch", "共享照片源文件缺失"))?;
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() != expected_size {
        return Err(v5_invalid(
            "checksum_mismatch",
            "共享照片源文件类型或大小不符",
        ));
    }
    let mut input = File::open(src)?;
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dst)
        .map_err(|_| v5_invalid("checksum_mismatch", "无法写入照片代文件"))?;
    let mut hasher = Sha256::new();
    let mut written = 0u64;
    let mut buf = [0u8; 64 * 1024];
    let result = (|| -> Result<(), StorageError> {
        loop {
            let n = input.read(&mut buf)?;
            if n == 0 {
                break;
            }
            written = written
                .checked_add(n as u64)
                .ok_or_else(|| v5_invalid("checksum_mismatch", "照片大小溢出"))?;
            if written > expected_size {
                return Err(v5_invalid("checksum_mismatch", "照片大小超出预期"));
            }
            hasher.update(&buf[..n]);
            output.write_all(&buf[..n])?;
        }
        output.flush()?;
        output.sync_all()?;
        Ok(())
    })();
    drop(output);
    if let Err(e) = result {
        let _ = fs::remove_file(dst);
        return Err(e);
    }
    if written != expected_size || format!("{:x}", hasher.finalize()) != expected_sha {
        let _ = fs::remove_file(dst);
        return Err(v5_invalid("checksum_mismatch", "共享照片内容校验失败"));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// external_sync 挂载
// ---------------------------------------------------------------------------

/// 列出 external_sync 票据的明细引用键（排序；含软删行；不含成员头像）。
pub fn external_photo_keys(ticket: &str, now_ms: i64) -> Result<Vec<String>, StorageError> {
    let _guard = lock_restore();
    let entry = lookup_v5_ticket(ticket)?;
    if let Some(err) = expired_error(ticket, &entry, now_ms) {
        return Err(err);
    }
    if entry.manifest.photos_mode != V5PhotosMode::ExternalSync {
        return Err(v5_invalid(
            ERR_INVALID_PHOTOS_MODE,
            "仅 external_sync 备份支持共享照片键",
        ));
    }
    let staged_db = entry.staging.join("db.sqlite");
    if !staged_db.is_file() {
        cleanup_ticket_and_staging(ticket, &entry.staging);
        return Err(v5_invalid(ERR_RESTORE_TICKET_INVALID, "暂存账本缺失"));
    }
    let conn = Connection::open_with_flags(&staged_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let refs = photo_sync::referenced_keys(&conn)?;
    Ok(refs.into_keys().collect())
}

/// 挂载 external_sync 共享照片（带 `now_ms`，便于确定性测试/桥层传时钟）。
#[allow(clippy::too_many_arguments)]
pub fn attach_external_photos(
    ticket: &str,
    photos_dir: &Path,
    manifest_path: &Path,
    allow_missing_photos: bool,
    now_ms: i64,
) -> Result<V5ExternalAttach, StorageError> {
    let _guard = lock_restore();
    let entry = lookup_v5_ticket(ticket)?;
    if let Some(err) = expired_error(ticket, &entry, now_ms) {
        return Err(err);
    }
    if entry.manifest.photos_mode != V5PhotosMode::ExternalSync {
        return Err(v5_invalid(
            ERR_INVALID_PHOTOS_MODE,
            "仅 external_sync 备份支持共享照片挂载",
        ));
    }
    let validation = validate_external_staging(
        &entry.staging,
        Some((photos_dir, manifest_path)),
        &entry.staging.join("db.sqlite"),
    )?;
    if !validation.missing.is_empty() && !allow_missing_photos {
        return Err(photo_missing_error(&validation.missing));
    }
    let attach = V5ExternalAttach {
        matched_count: validation.matched_count,
        missing_photo_keys: validation.missing,
        photo_key_set_sha256: validation.key_set_sha256,
    };
    if let Some(map) = v5_tickets().as_mut() {
        if let Some(current) = map.get_mut(ticket) {
            current.external_state = Some(attach.clone());
        }
    }
    Ok(attach)
}

/// 桥层冻结签名对应的 storage 包装（无 `now_ms`，用当前时钟）。
pub fn attach_rstar_external_photos(
    ticket: &str,
    photos_dir: &Path,
    manifest_path: &Path,
    allow_missing_photos: bool,
) -> Result<V5ExternalAttach, StorageError> {
    attach_external_photos(
        ticket,
        photos_dir,
        manifest_path,
        allow_missing_photos,
        restore_bundle::clock_ms(),
    )
}

/// 查询票据当前保留的成功挂载状态（失败/取消/过期不覆盖上一次成功值）。
pub fn external_attach_state(ticket: &str) -> Result<Option<V5ExternalAttach>, StorageError> {
    let _guard = lock_restore();
    let entry = lookup_v5_ticket(ticket)?;
    Ok(entry.external_state)
}

fn validate_external_staging(
    staging: &Path,
    explicit_paths: Option<(&Path, &Path)>,
    db_path: &Path,
) -> Result<ExternalValidation, StorageError> {
    let staging_meta = fs::symlink_metadata(staging)
        .map_err(|_| v5_invalid(ERR_RESTORE_TICKET_INVALID, "票据暂存目录缺失"))?;
    if staging_meta.file_type().is_symlink() || !staging_meta.is_dir() {
        return Err(v5_invalid("unsafe_path", "票据暂存根不是真实目录"));
    }
    let staging_canon = fs::canonicalize(staging)?;
    let expected_photos = staging_canon.join("photos");
    let expected_manifest = staging_canon.join("manifest.json");
    if let Some((photos_dir, manifest_path)) = explicit_paths {
        if photos_dir
            .components()
            .any(|c| matches!(c, Component::ParentDir))
            || manifest_path
                .components()
                .any(|c| matches!(c, Component::ParentDir))
        {
            return Err(v5_invalid(
                "unsafe_path",
                "照片目录/manifest 路径不得包含 `..`",
            ));
        }
        reject_symlink_components(staging, photos_dir)?;
        reject_symlink_components(staging, manifest_path)?;
        let photos_meta = match fs::symlink_metadata(photos_dir) {
            Ok(meta) => meta,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(v5_invalid(
                    "unsafe_path",
                    "photos_dir 缺失或不在冻结暂存布局内",
                ));
            }
            Err(e) => return Err(e.into()),
        };
        if photos_meta.file_type().is_symlink() || !photos_meta.is_dir() {
            return Err(v5_invalid("unsafe_path", "photos_dir 不是真实目录"));
        }
        if fs::canonicalize(photos_dir)? != expected_photos {
            return Err(v5_invalid(
                "unsafe_path",
                "photos_dir 不在票据私有暂存布局 <staging>/photos",
            ));
        }
        match fs::symlink_metadata(manifest_path) {
            Ok(meta) if meta.file_type().is_symlink() || !meta.is_file() => {
                return Err(v5_invalid("unsafe_path", "manifest_path 不是普通文件"));
            }
            Ok(_) => {
                if fs::canonicalize(manifest_path)? != expected_manifest {
                    return Err(v5_invalid(
                        "unsafe_path",
                        "manifest_path 不在票据私有暂存布局 <staging>/manifest.json",
                    ));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let parent_matches = manifest_path
                    .parent()
                    .and_then(|p| fs::canonicalize(p).ok())
                    .is_some_and(|p| p == staging_canon);
                let name_matches =
                    manifest_path.file_name().and_then(|n| n.to_str()) == Some("manifest.json");
                if parent_matches && name_matches {
                    return Err(v5_invalid(
                        ERR_INVALID_PHOTO_MANIFEST,
                        "共享照片 manifest 缺失",
                    ));
                }
                return Err(v5_invalid(
                    "unsafe_path",
                    "manifest_path 不在票据私有暂存布局内",
                ));
            }
            Err(e) => return Err(e.into()),
        }
    } else {
        match fs::symlink_metadata(&expected_photos) {
            Ok(meta) if !meta.file_type().is_symlink() && meta.is_dir() => {
                if fs::canonicalize(&expected_photos)? != expected_photos {
                    return Err(v5_invalid("unsafe_path", "暂存 photos 目录被重定向"));
                }
            }
            _ => return Err(v5_invalid("unsafe_path", "暂存 photos 目录不是真实目录")),
        }
        match fs::symlink_metadata(&expected_manifest) {
            Ok(meta) if !meta.file_type().is_symlink() && meta.is_file() => {
                if fs::canonicalize(&expected_manifest)? != expected_manifest {
                    return Err(v5_invalid("unsafe_path", "暂存 manifest 被重定向"));
                }
            }
            Ok(_) => {
                return Err(v5_invalid("unsafe_path", "暂存 manifest 不是普通文件"));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(v5_invalid(
                    ERR_INVALID_PHOTO_MANIFEST,
                    "共享照片 manifest 缺失",
                ));
            }
            Err(e) => return Err(e.into()),
        }
    }
    let manifest_meta = fs::symlink_metadata(&expected_manifest)?;
    if manifest_meta.len() > MAX_SHARED_PHOTO_MANIFEST_BYTES {
        return Err(v5_invalid(
            ERR_INVALID_PHOTO_MANIFEST,
            "共享照片 manifest 过大",
        ));
    }
    let manifest_bytes = fs::read(&expected_manifest)?;
    let manifest = parse_shared_photo_manifest(&manifest_bytes)?;
    let referenced = referenced_detail_keys(db_path)?;
    let mut missing = Vec::new();
    let mut present = Vec::new();
    for key in &referenced {
        let Some((size, sha256)) = manifest.get(key) else {
            missing.push(key.clone());
            continue;
        };
        let Ok(rel) = backup_package::safe_photo_key(key) else {
            missing.push(key.clone());
            continue;
        };
        let mut ancestors_real = true;
        let mut ancestor_missing = false;
        if let Some(parent) = rel.parent() {
            let mut cur = expected_photos.clone();
            for component in parent.components() {
                let Component::Normal(part) = component else {
                    ancestors_real = false;
                    break;
                };
                cur.push(part);
                match fs::symlink_metadata(&cur) {
                    Ok(meta) if !meta.file_type().is_symlink() && meta.is_dir() => {}
                    Ok(_) => {
                        return Err(v5_invalid(
                            "unsafe_path",
                            format!("共享照片父路径不是真实目录：{key}"),
                        ));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                        ancestor_missing = true;
                        break;
                    }
                    Err(e) => return Err(e.into()),
                }
            }
        }
        if !ancestors_real {
            return Err(v5_invalid(
                "unsafe_path",
                format!("共享照片父路径非法：{key}"),
            ));
        }
        if ancestor_missing {
            missing.push(key.clone());
            continue;
        }
        let file_path = expected_photos.join(&rel);
        let meta = match fs::symlink_metadata(&file_path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                missing.push(key.clone());
                continue;
            }
            Err(e) => return Err(e.into()),
        };
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(v5_invalid(
                "unsafe_path",
                format!("共享照片不是普通文件：{key}"),
            ));
        }
        if meta.len() != *size {
            return Err(v5_invalid(
                "checksum_mismatch",
                format!("共享照片大小不符：{key}"),
            ));
        }
        let got_sha = photo_sync::hash_file(&file_path)?;
        if got_sha != *sha256 {
            return Err(v5_invalid(
                "checksum_mismatch",
                format!("共享照片 SHA-256 不符：{key}"),
            ));
        }
        present.push(ExternalPresentKey {
            key: key.clone(),
            sha256: sha256.clone(),
            size: *size,
        });
    }
    let matched_count = i64::try_from(referenced.len() - missing.len()).unwrap_or(i64::MAX);
    let key_set_sha256 = backup_v5::photo_key_set_sha256(referenced.iter().map(String::as_str));
    Ok(ExternalValidation {
        matched_count,
        missing,
        present,
        key_set_sha256,
    })
}

fn referenced_detail_keys(db_path: &Path) -> Result<Vec<String>, StorageError> {
    if !db_path.is_file() {
        return Err(v5_invalid(ERR_RESTORE_TICKET_INVALID, "暂存账本缺失"));
    }
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let refs = photo_sync::referenced_keys(&conn)?;
    Ok(refs.into_keys().collect())
}

fn reject_symlink_components(root: &Path, target: &Path) -> Result<(), StorageError> {
    let Ok(rel) = target.strip_prefix(root) else {
        return Ok(());
    };
    let mut cur = root.to_path_buf();
    for component in rel.components() {
        match component {
            Component::CurDir => {}
            Component::Normal(part) => {
                cur.push(part);
                match fs::symlink_metadata(&cur) {
                    Ok(meta) if meta.file_type().is_symlink() => {
                        return Err(v5_invalid("unsafe_path", "显式路径经过符号链接/junction"));
                    }
                    Ok(_) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
                    Err(e) => return Err(e.into()),
                }
            }
            _ => {
                return Err(v5_invalid("unsafe_path", "显式路径含非法段"));
            }
        }
    }
    Ok(())
}

fn parse_shared_photo_manifest(
    bytes: &[u8],
) -> Result<BTreeMap<String, (u64, String)>, StorageError> {
    let text = std::str::from_utf8(bytes)
        .map_err(|_| v5_invalid(ERR_INVALID_PHOTO_MANIFEST, "共享照片 manifest 非 UTF-8"))?;
    let value = strict_json::parse(text).ok_or_else(|| {
        v5_invalid(
            ERR_INVALID_PHOTO_MANIFEST,
            "共享照片 manifest 不是严格 JSON",
        )
    })?;
    if json_contains_float(&value) {
        return Err(v5_invalid(
            ERR_INVALID_PHOTO_MANIFEST,
            "共享照片 manifest 不允许浮点数值",
        ));
    }
    let strict_json::Value::Obj(fields) = value else {
        return Err(v5_invalid(
            ERR_INVALID_PHOTO_MANIFEST,
            "共享照片 manifest 顶层必须是对象",
        ));
    };
    match unique_json_field(&fields, "format")? {
        Some(strict_json::Value::Str(format)) if format == SHARED_PHOTO_MANIFEST_FORMAT => {}
        Some(_) => {
            return Err(v5_invalid(
                ERR_INVALID_PHOTO_MANIFEST,
                "共享照片 manifest format 不支持",
            ));
        }
        None => {
            return Err(v5_invalid(
                ERR_INVALID_PHOTO_MANIFEST,
                "共享照片 manifest 缺 format",
            ));
        }
    }
    for name in ["manifest_version", "created_ms"] {
        if let Some(value) = unique_json_field(&fields, name)? {
            match value {
                strict_json::Value::Int(n) if *n >= 0 => {}
                _ => {
                    return Err(v5_invalid(
                        ERR_INVALID_PHOTO_MANIFEST,
                        format!("共享照片 manifest {name} 非法"),
                    ));
                }
            }
        }
    }
    if let Some(value) = unique_json_field(&fields, "device_id")? {
        if !matches!(value, strict_json::Value::Str(_)) {
            return Err(v5_invalid(
                ERR_INVALID_PHOTO_MANIFEST,
                "共享照片 manifest device_id 非法",
            ));
        }
    }
    let Some(strict_json::Value::Arr(items)) = unique_json_field(&fields, "photos")? else {
        return Err(v5_invalid(
            ERR_INVALID_PHOTO_MANIFEST,
            "共享照片 manifest photos 必须是数组",
        ));
    };
    if items.len() > backup_package::MAX_PHOTOS {
        return Err(v5_invalid(
            ERR_INVALID_PHOTO_MANIFEST,
            "共享照片 manifest 条目过多",
        ));
    }
    let mut out = BTreeMap::new();
    for item in items {
        let strict_json::Value::Obj(item_fields) = item else {
            return Err(v5_invalid(
                ERR_INVALID_PHOTO_MANIFEST,
                "共享照片 manifest 条目必须是对象",
            ));
        };
        let key = match unique_json_field(item_fields, "key")? {
            Some(strict_json::Value::Str(key)) => key.clone(),
            _ => {
                return Err(v5_invalid(
                    ERR_INVALID_PHOTO_MANIFEST,
                    "共享照片 manifest 条目缺 key",
                ));
            }
        };
        backup_package::safe_photo_key(&key)
            .map_err(|_| v5_invalid(ERR_INVALID_PHOTO_MANIFEST, "共享照片 manifest 键非法"))?;
        let sha256 = match unique_json_field(item_fields, "sha256")? {
            Some(strict_json::Value::Str(sha)) if is_lower_hex_64(sha) => sha.clone(),
            _ => {
                return Err(v5_invalid(
                    ERR_INVALID_PHOTO_MANIFEST,
                    "共享照片 manifest 条目 sha256 非法",
                ));
            }
        };
        let size = match unique_json_field(item_fields, "size")? {
            Some(strict_json::Value::Int(size))
                if *size >= 0
                    && u64::try_from(*size)
                        .map(|s| s <= backup_package::MAX_PHOTO_BYTES)
                        .unwrap_or(false) =>
            {
                u64::try_from(*size).unwrap_or(0)
            }
            _ => {
                return Err(v5_invalid(
                    ERR_INVALID_PHOTO_MANIFEST,
                    "共享照片 manifest 条目 size 非法",
                ));
            }
        };
        if let Some(value) = unique_json_field(item_fields, "file_id")? {
            if !matches!(value, strict_json::Value::Str(_)) {
                return Err(v5_invalid(
                    ERR_INVALID_PHOTO_MANIFEST,
                    "共享照片 manifest 条目 file_id 非法",
                ));
            }
        }
        if out.insert(key.clone(), (size, sha256)).is_some() {
            return Err(v5_invalid(
                ERR_INVALID_PHOTO_MANIFEST,
                format!("共享照片 manifest 键重复：{key}"),
            ));
        }
    }
    Ok(out)
}

fn unique_json_field<'a>(
    fields: &'a [(String, strict_json::Value)],
    name: &str,
) -> Result<Option<&'a strict_json::Value>, StorageError> {
    let mut found = None;
    for (key, value) in fields {
        if key == name {
            if found.is_some() {
                return Err(v5_invalid(
                    ERR_INVALID_PHOTO_MANIFEST,
                    format!("共享照片 manifest 字段重复：{name}"),
                ));
            }
            found = Some(value);
        }
    }
    Ok(found)
}

fn json_contains_float(value: &strict_json::Value) -> bool {
    match value {
        strict_json::Value::Float(_) => true,
        strict_json::Value::Arr(items) => items.iter().any(json_contains_float),
        strict_json::Value::Obj(fields) => fields.iter().any(|(_, v)| json_contains_float(v)),
        _ => false,
    }
}

fn is_lower_hex_64(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use crate::backup_package::{RuleInput, RuleSubscriptionInput};
    use crate::backup_v5::V5PhotoScope;
    use crate::restore_bundle::JournalReadError;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    const PW: &str = "synthetic-pass-123";
    const CREATED: i64 = 1_700_000_000_000;
    const NOW: i64 = 1_700_000_600_000;
    const LATER: i64 = 1_700_000_700_000;
    const EXPIRED: i64 = 1_700_003_000_000;

    const EMBEDDED_KEYS: [&str; 6] = [
        "book_1/a.jpg",
        "book_1/avatar.png",
        "book_1/avatar_deleted.png",
        "book_1/b.png",
        "book_1/deleted_only.jpg",
        "book_2/c.webp",
    ];
    const DETAIL_KEYS: [&str; 4] = [
        "book_1/a.jpg",
        "book_1/b.png",
        "book_1/deleted_only.jpg",
        "book_2/c.webp",
    ];
    const PKG_SETTINGS: [(&str, &str); 4] = [
        ("app_language", "zh"),
        ("custom_reminders", "source-reminders"),
        ("theme_mode", "dark"),
        ("ui_report_preset", "trend"),
    ];
    const PKG_LEDGER: [(&str, &str); 5] = [
        ("auto_book_id", "9"),
        ("auto_draft:42", "package-draft"),
        ("current_book_id", "1"),
        ("home_data_slots", "package-slots"),
        ("saved_filters_1", "f1"),
    ];
    const PKG_UNKNOWN: [(&str, &str); 2] =
        [("custom_future:1", "keep"), ("future_unknown", "keep-me")];
    const PKG_EXCLUDED: [(&str, &str); 7] = [
        ("alipan_token_bundle", "PKG-SECRET"),
        ("auto_claim:1", "1"),
        ("auto_draft_row:7", "row"),
        ("auto_event:old", "v1"),
        ("auto_event:v2:e", "v2"),
        ("backup_last_ms", "1"),
        ("cloud_plain_upload_ack", "package-ack"),
    ];
    const LOCAL_SETTINGS: [(&str, &str); 5] = [
        ("app_language", "en"),
        ("custom_reminders", "local-reminders"),
        ("dynamic_theme", "on"),
        ("theme_mode", "light"),
        ("ui_report_preset", "old"),
    ];
    const LOCAL_EXCLUDED: [(&str, &str); 5] = [
        ("alipan_token_bundle", "LOCAL-SECRET"),
        ("auto_draft_row:9", "row9"),
        ("auto_event:v1:local", "local-v1"),
        ("backup_last_ms", "7"),
        ("cloud_plain_upload_ack", "local-ack"),
    ];
    const RULE_OVERRIDE: &[u8] = b"[meta]\nschema = 1\nnew = 1\n";
    const RULE_SUB: &[u8] = b"{\"rule\":\"new\"}";
    const OLD_OVERRIDE: &[u8] = b"[meta]\nschema = 1\nold = 1\n";
    const OLD_SUB: &[u8] = b"{\"rule\":\"old\"}";

    static COUNTER: AtomicU64 = AtomicU64::new(0);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> Self {
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let n = COUNTER.fetch_add(1, Ordering::SeqCst);
            let path = std::env::temp_dir().join(format!(
                "rstar-v5-restore-{tag}-{}-{nanos}-{n}",
                std::process::id()
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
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

    fn pkg_sub_name() -> String {
        format!("{}.json", "a".repeat(64))
    }

    fn old_sub_name() -> String {
        format!("{}.json", "c".repeat(64))
    }

    fn photo_bytes(key: &str) -> Vec<u8> {
        format!("v5-photo:{key}:{}", key.len()).into_bytes()
    }

    fn write_key_file(root: &Path, key: &str, bytes: &[u8]) -> PathBuf {
        let rel = crate::backup_package::safe_photo_key(key).unwrap();
        let path = root.join(rel);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, bytes).unwrap();
        path
    }

    fn write_gen(photo_root: &Path, gen: &str, keys: &[&str]) {
        let photos_dir = photo_root.join(gen).join("photos");
        for key in keys {
            write_key_file(&photos_dir, key, &photo_bytes(key));
        }
        restore_bundle::write_current(photo_root, gen).unwrap();
    }

    fn current_gen(photo_root: &Path) -> String {
        fs::read_to_string(photo_root.join("CURRENT"))
            .unwrap()
            .trim()
            .to_string()
    }

    fn reopen(path: &Path) -> Result<Connection, StorageError> {
        let conn = Connection::open(path)?;
        crate::apply_pragmas(&conn, true)?;
        crate::migrate::migrate(&conn)?;
        Ok(conn)
    }

    fn make_source_db(path: &Path, version: i32) {
        let conn = Connection::open(path).unwrap();
        crate::apply_pragmas(&conn, false).unwrap();
        if version >= 13 {
            crate::migrate::migrate(&conn).unwrap();
        } else {
            crate::migrate::migrate_up_to(&conn, version).unwrap();
        }
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币'), (1, 'USD', '美元');
             INSERT INTO books(id, name, deleted) VALUES (1, '合成账本', 0), (2, '美元账本', 0);
             INSERT INTO members(id, book_id, name, deleted, avatar_path) VALUES
                 (1, 1, '成员甲', 0, 'book_1/avatar.png'),
                 (2, 1, '成员乙', 1, 'book_1/avatar_deleted.png');
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id, deleted, img_json) VALUES
                 (100, 1, 0, 1000, 12345, 0, 0, '{\"s\":[\"book_1/a.jpg\",\"book_1/b.png\"]}'),
                 (101, 2, 0, 2000, 5000, 1, 0, '{\"s\":[\"book_2/c.webp\"]}'),
                 (102, 1, 0, 3000, 777, 0, 1, '{\"s\":[\"book_1/deleted_only.jpg\"]}');",
        )
        .unwrap();
        for (key, value) in PKG_SETTINGS
            .iter()
            .chain(PKG_LEDGER.iter())
            .chain(PKG_UNKNOWN.iter())
            .chain(PKG_EXCLUDED.iter())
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

    fn make_target_db(path: &Path, book: i64) {
        let conn = Connection::open(path).unwrap();
        crate::apply_pragmas(&conn, false).unwrap();
        crate::migrate::migrate(&conn).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO books(id, name, deleted) VALUES (?1, '本机账本', 0)",
            [book],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id, deleted)
             VALUES (?1, ?2, 0, 1000, 42, 0, 0)",
            rusqlite::params![book * 1000, book],
        )
        .unwrap();
        for (key, value) in LOCAL_SETTINGS.iter().chain(LOCAL_EXCLUDED.iter()) {
            conn.execute(
                "INSERT INTO configs(key, value) VALUES (?1, ?2)",
                rusqlite::params![key, value],
            )
            .unwrap();
        }
        for (key, value) in [
            ("current_book_id", book.to_string()),
            ("home_data_slots", "local-slots".to_string()),
            ("saved_filters_9", "lf".to_string()),
            ("auto_draft:42", "local-draft".to_string()),
            ("local_unknown", "keep-local".to_string()),
            ("future_unknown", "local-unknown".to_string()),
        ] {
            conn.execute(
                "INSERT INTO configs(key, value) VALUES (?1, ?2)",
                rusqlite::params![key, value],
            )
            .unwrap();
        }
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
    }

    fn write_live_rules(root: &Path, ov: &[u8], sub_name: &str, sub: &[u8]) {
        fs::create_dir_all(root.join("subscriptions")).unwrap();
        fs::write(root.join("auto_overrides.ini"), ov).unwrap();
        fs::write(root.join("subscriptions").join(sub_name), sub).unwrap();
    }

    fn live_rules(root: &Path) -> BTreeMap<String, Vec<u8>> {
        let mut out = BTreeMap::new();
        if let Ok(bytes) = fs::read(root.join("auto_overrides.ini")) {
            out.insert("auto_overrides.ini".to_string(), bytes);
        }
        let subs = root.join("subscriptions");
        if let Ok(entries) = fs::read_dir(&subs) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if let Ok(bytes) = fs::read(entry.path()) {
                    out.insert(format!("subscriptions/{name}"), bytes);
                }
            }
        }
        out
    }

    fn tmp_dirs(root: &Path, prefix: &str) -> Vec<String> {
        match fs::read_dir(root) {
            Ok(entries) => entries
                .flatten()
                .filter_map(|e| e.file_name().to_str().map(str::to_string))
                .filter(|name| name.starts_with(prefix))
                .collect(),
            Err(_) => Vec::new(),
        }
    }

    fn rollback_dirs(root: &Path) -> Vec<String> {
        tmp_dirs(root, restore_bundle::RESTORE_ROLLBACK_PREFIX)
    }

    fn new_dirs(root: &Path) -> Vec<String> {
        tmp_dirs(root, restore_bundle::RESTORE_NEW_PREFIX)
    }

    fn write_pkg(
        dir: &Path,
        source_db: &Path,
        tag: &str,
        password: Option<&str>,
        mode: V5PhotosMode,
        with_rules: bool,
    ) -> (PathBuf, V5Manifest) {
        let out = dir.join(format!("{tag}.rstar"));
        let input_dir = dir.join(format!("{tag}-inputs"));
        fs::create_dir_all(&input_dir).unwrap();
        let mut photos = Vec::new();
        if mode == V5PhotosMode::Embedded {
            for (i, key) in EMBEDDED_KEYS.iter().enumerate() {
                let path = input_dir.join(format!("photo-{i}.bin"));
                fs::write(&path, photo_bytes(key)).unwrap();
                photos.push(backup_package::PhotoInput {
                    key: (*key).to_string(),
                    path,
                });
            }
        }
        let rules = if with_rules {
            let ov = input_dir.join("rules-override.ini");
            fs::write(&ov, RULE_OVERRIDE).unwrap();
            let sub = input_dir.join(pkg_sub_name());
            fs::write(&sub, RULE_SUB).unwrap();
            RuleInput {
                override_path: Some(ov),
                subscriptions: vec![RuleSubscriptionInput {
                    file_name: pkg_sub_name(),
                    path: sub,
                }],
            }
        } else {
            RuleInput::empty()
        };
        let written = backup_v5::write_v5_package(
            source_db, &photos, &rules, &out, password, CREATED, "1.2.3", mode,
        )
        .unwrap();
        (out, written.manifest)
    }

    fn ticket_staging(ticket: &str) -> PathBuf {
        lookup_v5_ticket(ticket).unwrap().staging
    }

    fn config_value(conn: &Connection, key: &str) -> Option<String> {
        conn.query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
            r.get::<_, String>(0)
        })
        .ok()
    }

    fn live_config(db: &Path, key: &str) -> Option<String> {
        let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        config_value(&conn, key)
    }

    #[allow(clippy::too_many_arguments)]
    fn commit_selected(
        slot: &mut Option<Connection>,
        db: &Path,
        photo_root: &Path,
        rules_root: Option<&Path>,
        safety: &Path,
        ticket: &str,
        now_ms: i64,
        domains: &[V5Domain],
        allow_missing: bool,
        token: Option<&str>,
    ) -> V5RestoreAttempt {
        commit_restore_selected(
            slot,
            db,
            photo_root,
            rules_root,
            safety,
            ticket,
            now_ms,
            domains,
            allow_missing,
            token,
            reopen,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn commit_selected_crash(
        slot: &mut Option<Connection>,
        db: &Path,
        photo_root: &Path,
        rules_root: Option<&Path>,
        safety: &Path,
        ticket: &str,
        now_ms: i64,
        domains: &[V5Domain],
        crash: Option<V5FailPoint>,
    ) -> V5RestoreAttempt {
        let _guard = lock_restore();
        commit_v5_inner(
            slot, db, photo_root, rules_root, safety, ticket, now_ms, domains, false, None,
            &reopen, crash,
        )
    }

    fn attempt_err_code(attempt: V5RestoreAttempt, code: &str) -> String {
        let err = attempt.result.unwrap_err().to_string();
        assert!(err.contains(code), "expected `{code}`, got `{err}`");
        err
    }

    fn no_restore_leftovers(db: &Path, rules: &Path) {
        let journal = db.parent().unwrap().join(JOURNAL_FILE);
        assert!(!journal.exists(), "journal 应已清理");
        assert!(rollback_dirs(rules).is_empty(), "规则回滚目录应已清理");
        assert!(new_dirs(rules).is_empty(), "规则暂存目录应已清理");
        assert!(!restore_bundle::rollback_incomplete_marker_present(rules));
    }

    // -----------------------------------------------------------------------
    // 预览/票据/选域
    // -----------------------------------------------------------------------

    #[test]
    fn v5_preview_fields_tickets_and_mode_checks() {
        let dir = TempDir::new("preview");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, manifest) = write_pkg(
            dir.path(),
            &source,
            "embedded",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());

        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        assert_eq!(preview.format_version, 5);
        assert_eq!(
            preview.domains,
            vec![
                V5Domain::Ledger,
                V5Domain::Settings,
                V5Domain::Rules,
                V5Domain::Photos
            ]
        );
        assert_eq!(preview.photos_mode, V5PhotosMode::Embedded);
        assert_eq!(preview.photo_scope, V5PhotoScope::DetailsAndAvatars);
        assert_eq!(preview.photo_manifest_version, 1);
        assert_eq!(preview.photo_key_set_sha256, manifest.photo_key_set_sha256);
        assert_eq!(preview.device_name, None);
        assert_eq!(preview.install_id, None);
        assert_eq!(preview.external_staging_dir, None);
        assert!(preview.domain_selection_supported);
        assert!(!preview.external_photo_manifest_required);
        assert_eq!(preview.photo_count, 6);
        assert!(preview.encrypted);
        assert!(preview.rules_in_backup);
        assert!(preview.rule_override_present);
        assert_eq!(preview.rule_subscription_count, 1);
        assert_eq!(preview.schema_version, 13);
        assert!(!preview.migration_required);
        assert!(preview.confirm_token.is_none());
        assert_eq!(preview.detail_count, 2);
        assert_eq!(preview.amount_sum_cents, 17_345);
        assert_eq!(preview.book_count, 2);
        assert_eq!(preview.current_book_id, 1);

        let staging = ticket_staging(&preview.ticket);
        assert!(staging.exists());
        assert!(stage.exists());
        assert!(external_photo_keys(&preview.ticket, NOW)
            .unwrap_err()
            .to_string()
            .contains(ERR_INVALID_PHOTOS_MODE));
        assert!(attach_external_photos(
            &preview.ticket,
            &stage,
            &stage.join("manifest.json"),
            false,
            NOW
        )
        .is_err());

        // 外部模式：明文、无照片段、共享 manifest 必填
        let (ext_pkg, ext_manifest) = write_pkg(
            dir.path(),
            &source,
            "external",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let ext_preview = restore_bundle::inspect_bundle(
            &ext_pkg,
            None,
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW + 10,
        )
        .unwrap();
        assert_eq!(ext_preview.format_version, 5);
        assert_eq!(ext_preview.photos_mode, V5PhotosMode::ExternalSync);
        assert_eq!(ext_preview.photo_scope, V5PhotoScope::DetailsOnly);
        assert_eq!(ext_preview.photo_manifest_version, 1);
        assert_eq!(
            ext_preview.photo_key_set_sha256,
            ext_manifest.photo_key_set_sha256
        );
        assert!(!ext_preview.encrypted);
        assert_eq!(ext_preview.photo_count, 0);
        assert!(ext_preview.rules_in_backup);
        assert!(!ext_preview.rule_override_present);
        assert_eq!(ext_preview.rule_subscription_count, 0);
        assert!(ext_preview.external_photo_manifest_required);
        let ext_stage = PathBuf::from(ext_preview.external_staging_dir.clone().unwrap());
        assert!(ext_stage.is_dir());
        assert_eq!(
            external_photo_keys(&ext_preview.ticket, NOW + 10).unwrap(),
            DETAIL_KEYS
                .iter()
                .map(|s| (*s).to_string())
                .collect::<Vec<_>>()
        );

        // 取消清理暂存并使票据失效
        let ext_staging = ticket_staging(&ext_preview.ticket);
        restore_bundle::cancel_restore(&ext_preview.ticket).unwrap();
        assert!(!ext_staging.exists());
        assert!(external_photo_keys(&ext_preview.ticket, NOW + 10).is_err());
        assert!(restore_bundle::cancel_restore(&ext_preview.ticket).is_err());

        // 过期清理暂存并使票据失效
        let expired_preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let expired_staging = ticket_staging(&expired_preview.ticket);
        let err = attempt_err_code(
            commit_selected(
                &mut slot,
                &db,
                &photos,
                Some(&rules),
                &safety,
                &expired_preview.ticket,
                EXPIRED,
                &[V5Domain::Ledger],
                false,
                None,
            ),
            ERR_RESTORE_TICKET_EXPIRED,
        );
        assert!(err.contains("过期"), "{err}");
        assert!(!expired_staging.exists());
        assert!(lookup_v5_ticket(&expired_preview.ticket).is_err());
        assert!(lookup_v5_ticket("v5-missing-ticket").is_err());
    }

    #[test]
    fn invalid_domain_selection_rejected_without_side_effects() {
        let dir = TempDir::new("invalid_selection");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, manifest) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let db_before = restore_bundle::file_digest(&db).unwrap();
        let rules_before = live_rules(&rules);

        let cases: Vec<Vec<V5Domain>> = vec![
            Vec::new(),
            vec![V5Domain::Photos],
            vec![V5Domain::Settings, V5Domain::Photos],
        ];
        for domains in cases {
            let preview = restore_bundle::inspect_bundle(
                &pkg,
                Some(PW),
                &stage,
                slot.as_ref(),
                Some(&rules),
                NOW,
            )
            .unwrap();
            let staging = ticket_staging(&preview.ticket);
            attempt_err_code(
                commit_selected(
                    &mut slot,
                    &db,
                    &photos,
                    Some(&rules),
                    &safety,
                    &preview.ticket,
                    NOW,
                    &domains,
                    false,
                    None,
                ),
                ERR_INVALID_DOMAIN_SELECTION,
            );
            assert!(!staging.exists(), "终态非法选域应清理暂存");
            assert!(lookup_v5_ticket(&preview.ticket).is_err());
        }

        // 非包内域/缺 settings/rules 域（直接校验状态机）
        let mut no_rules = manifest.clone();
        no_rules.rules = None;
        no_rules.domains = vec![V5Domain::Ledger, V5Domain::Settings, V5Domain::Photos];
        assert!(normalize_selection(&[V5Domain::Rules], &no_rules)
            .unwrap_err()
            .to_string()
            .contains(ERR_INVALID_DOMAIN_SELECTION));
        let mut no_settings = manifest.clone();
        no_settings.settings = None;
        no_settings.domains = vec![V5Domain::Ledger, V5Domain::Rules, V5Domain::Photos];
        assert!(normalize_selection(&[V5Domain::Settings], &no_settings)
            .unwrap_err()
            .to_string()
            .contains(ERR_INVALID_DOMAIN_SELECTION));

        assert_eq!(restore_bundle::file_digest(&db).unwrap(), db_before);
        assert_eq!(live_rules(&rules), rules_before);
        assert_eq!(current_gen(&photos), "gen-old");
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
        assert!(photo_sync::read_db_epoch(&db).unwrap().is_none());
    }

    // -----------------------------------------------------------------------
    // settings-only
    // -----------------------------------------------------------------------

    #[test]
    fn settings_only_single_transaction_upsert_and_retry() {
        let dir = TempDir::new("settings_only");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let rules_before = live_rules(&rules);

        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let staging = ticket_staging(&preview.ticket);

        // 在 theme_mode 更新时注入失败，验证整事务回滚且票据保留。
        slot.as_ref()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER v5_abort_theme BEFORE UPDATE ON configs
                 WHEN NEW.key = 'theme_mode'
                 BEGIN SELECT RAISE(ABORT, 'injected_tx_failure'); END;",
            )
            .unwrap();
        let err = attempt_err_code(
            commit_selected(
                &mut slot,
                &db,
                &photos,
                Some(&rules),
                &safety,
                &preview.ticket,
                NOW,
                &[V5Domain::Settings],
                false,
                None,
            ),
            "injected_tx_failure",
        );
        assert!(err.contains("injected_tx_failure"));
        assert!(staging.exists(), "失败应保留票据与暂存");
        assert_eq!(live_config(&db, "app_language").as_deref(), Some("en"));
        assert_eq!(
            live_config(&db, "custom_reminders").as_deref(),
            Some("local-reminders")
        );
        assert_eq!(live_config(&db, "theme_mode").as_deref(), Some("light"));
        assert_eq!(live_config(&db, "current_book_id").as_deref(), Some("9"));
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());

        slot.as_ref()
            .unwrap()
            .execute_batch("DROP TRIGGER v5_abort_theme;")
            .unwrap();
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings],
            false,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotApplicable);
        let outcome = attempt.result.unwrap();
        assert!(!outcome.ledger_restored);
        assert!(outcome.settings_restored);
        assert!(!outcome.rules_restored);
        assert!(!outcome.photos_restored);
        assert_eq!(outcome.epoch, 0);
        assert_eq!(outcome.at_ms, 0);
        assert_eq!(outcome.photos_generation, "");
        assert_eq!(outcome.selected_domains, vec![V5Domain::Settings]);
        assert!(outcome.safety_copy.is_none());
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());

        let conn = Connection::open(&db).unwrap();
        assert_eq!(config_value(&conn, "app_language").as_deref(), Some("zh"));
        assert_eq!(
            config_value(&conn, "custom_reminders").as_deref(),
            Some("source-reminders")
        );
        assert_eq!(config_value(&conn, "theme_mode").as_deref(), Some("dark"));
        assert_eq!(
            config_value(&conn, "ui_report_preset").as_deref(),
            Some("trend")
        );
        // 包内不存在的本机设置键保留
        assert_eq!(config_value(&conn, "dynamic_theme").as_deref(), Some("on"));
        // Ledger/Excluded/未知键不触
        assert_eq!(config_value(&conn, "current_book_id").as_deref(), Some("9"));
        assert_eq!(
            config_value(&conn, "home_data_slots").as_deref(),
            Some("local-slots")
        );
        assert_eq!(
            config_value(&conn, "alipan_token_bundle").as_deref(),
            Some("LOCAL-SECRET")
        );
        assert_eq!(
            config_value(&conn, "cloud_plain_upload_ack").as_deref(),
            Some("local-ack")
        );
        assert_eq!(
            config_value(&conn, "local_unknown").as_deref(),
            Some("keep-local")
        );
        // 实体表/照片/规则/epoch 均未动
        let book: i64 = conn
            .query_row("SELECT id FROM books LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 9);
        let detail: i64 = conn
            .query_row("SELECT amount_cents FROM details LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(detail, 42);
        drop(conn);
        assert_eq!(live_rules(&rules), rules_before);
        assert_eq!(current_gen(&photos), "gen-old");
        assert!(photo_sync::read_db_epoch(&db).unwrap().is_none());
        no_restore_leftovers(&db, &rules);
    }

    // -----------------------------------------------------------------------
    // rules-only / settings+rules
    // -----------------------------------------------------------------------

    #[test]
    fn rules_only_commit_replaces_rules_clears_marker_and_keeps_entities() {
        let dir = TempDir::new("rules_only");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        restore_bundle::write_rollback_incomplete_marker(&rules, "pre", NOW).unwrap();
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());

        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            false,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome = attempt.result.unwrap();
        assert!(!outcome.ledger_restored);
        assert!(outcome.rules_restored);
        assert!(!outcome.settings_restored);
        assert_eq!(outcome.epoch, 0);
        assert_eq!(outcome.at_ms, 0);
        assert_eq!(outcome.selected_domains, vec![V5Domain::Rules]);
        let safety_copy = outcome.rules_safety_copy.unwrap();
        assert!(safety_copy.exists());
        assert_eq!(
            live_rules(&rules),
            BTreeMap::from([
                ("auto_overrides.ini".to_string(), RULE_OVERRIDE.to_vec()),
                (
                    format!("subscriptions/{}", pkg_sub_name()),
                    RULE_SUB.to_vec()
                ),
            ])
        );
        assert_eq!(live_config(&db, "app_language").as_deref(), Some("en"));
        assert_eq!(live_config(&db, "current_book_id").as_deref(), Some("9"));
        let conn = Connection::open(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 9);
        drop(conn);
        assert_eq!(current_gen(&photos), "gen-old");
        assert!(photo_sync::read_db_epoch(&db).unwrap().is_none());
        no_restore_leftovers(&db, &rules);
    }

    #[test]
    fn rules_only_empty_set_and_settings_plus_rules() {
        // 空规则集合合法
        let dir = TempDir::new("rules_empty");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            false,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            false,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome = attempt.result.unwrap();
        assert!(outcome.rules_restored);
        assert!(outcome.rules_safety_copy.is_some());
        assert!(live_rules(&rules).is_empty());
        no_restore_leftovers(&db, &rules);

        // settings+rules：规则 + 设置都应用，实体表/照片/epoch 不动，预置 marker 清除
        let dir2 = TempDir::new("settings_rules");
        let source2 = dir2.path().join("source.db");
        make_source_db(&source2, 13);
        let (pkg2, _) = write_pkg(
            dir2.path(),
            &source2,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db2 = dir2.path().join("ledger.db");
        make_target_db(&db2, 9);
        let photos2 = dir2.path().join("photos");
        write_gen(&photos2, "gen-old", &EMBEDDED_KEYS);
        let rules2 = dir2.path().join("rules");
        write_live_rules(&rules2, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        restore_bundle::write_rollback_incomplete_marker(&rules2, "pre", NOW).unwrap();
        let safety2 = dir2.path().join("safety");
        let stage2 = dir2.path().join("stage");
        let mut slot2 = Some(reopen(&db2).unwrap());
        let preview2 = restore_bundle::inspect_bundle(
            &pkg2,
            Some(PW),
            &stage2,
            slot2.as_ref(),
            Some(&rules2),
            NOW,
        )
        .unwrap();
        let attempt2 = commit_selected(
            &mut slot2,
            &db2,
            &photos2,
            Some(&rules2),
            &safety2,
            &preview2.ticket,
            NOW,
            &[V5Domain::Rules, V5Domain::Settings],
            false,
            None,
        );
        assert_eq!(attempt2.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome2 = attempt2.result.unwrap();
        assert!(!outcome2.ledger_restored);
        assert!(outcome2.settings_restored);
        assert!(outcome2.rules_restored);
        assert_eq!(
            outcome2.selected_domains,
            vec![V5Domain::Settings, V5Domain::Rules]
        );
        assert_eq!(outcome2.epoch, 0);
        assert_eq!(outcome2.at_ms, 0);
        assert_eq!(live_config(&db2, "app_language").as_deref(), Some("zh"));
        assert_eq!(
            live_config(&db2, "custom_reminders").as_deref(),
            Some("source-reminders")
        );
        assert_eq!(live_config(&db2, "dynamic_theme").as_deref(), Some("on"));
        assert_eq!(live_config(&db2, "current_book_id").as_deref(), Some("9"));
        let conn2 = Connection::open(&db2).unwrap();
        let book2: i64 = conn2
            .query_row("SELECT id FROM books LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book2, 9);
        drop(conn2);
        assert_eq!(
            live_rules(&rules2),
            BTreeMap::from([
                ("auto_overrides.ini".to_string(), RULE_OVERRIDE.to_vec()),
                (
                    format!("subscriptions/{}", pkg_sub_name()),
                    RULE_SUB.to_vec()
                ),
            ])
        );
        assert_eq!(current_gen(&photos2), "gen-old");
        assert!(photo_sync::read_db_epoch(&db2).unwrap().is_none());
        no_restore_leftovers(&db2, &rules2);
    }

    // -----------------------------------------------------------------------
    // ledger 选域矩阵
    // -----------------------------------------------------------------------

    #[test]
    fn ledger_only_keeps_photos_rules_and_local_configs() {
        let dir = TempDir::new("ledger_only");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let old_gen_bytes = fs::read(photos.join("gen-old/photos/book_1/a.jpg")).unwrap();
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let rules_before = live_rules(&rules);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());

        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger],
            false,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotApplicable);
        let outcome = attempt.result.unwrap();
        assert!(outcome.ledger_restored);
        assert!(outcome.replaced);
        assert!(!outcome.settings_restored);
        assert!(!outcome.rules_restored);
        assert!(!outcome.photos_restored);
        assert_eq!(outcome.photos_generation, "gen-old");
        assert!(outcome.missing_photo_keys.is_empty());
        assert_eq!(outcome.selected_domains, vec![V5Domain::Ledger]);
        assert_eq!(outcome.epoch, 1);
        assert_eq!(outcome.at_ms, NOW);
        let safety_copy = outcome.safety_copy.unwrap();
        assert!(safety_copy.exists());
        assert!(outcome.safety_photos.is_none());
        assert!(outcome.rules_safety_copy.is_none());

        let epoch = photo_sync::read_db_epoch(&db).unwrap().unwrap();
        assert_eq!(epoch.epoch, 1);
        assert_eq!(epoch.at_ms, NOW);

        let conn = Connection::open(&db).unwrap();
        let books: Vec<i64> = conn
            .prepare("SELECT id FROM books ORDER BY id")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        assert_eq!(books, vec![1, 2]);
        let soft_deleted: (i64, Option<String>) = conn
            .query_row(
                "SELECT deleted, img_json FROM details WHERE id = 102",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(
            soft_deleted,
            (1, Some("{\"s\":[\"book_1/deleted_only.jpg\"]}".into()))
        );
        // 包内 Ledger/未知键留库
        assert_eq!(config_value(&conn, "current_book_id").as_deref(), Some("1"));
        assert_eq!(config_value(&conn, "auto_book_id").as_deref(), Some("9"));
        assert_eq!(
            config_value(&conn, "home_data_slots").as_deref(),
            Some("package-slots")
        );
        assert_eq!(
            config_value(&conn, "auto_draft:42").as_deref(),
            Some("package-draft")
        );
        assert_eq!(
            config_value(&conn, "saved_filters_1").as_deref(),
            Some("f1")
        );
        assert_eq!(
            config_value(&conn, "custom_future:1").as_deref(),
            Some("keep")
        );
        assert_eq!(
            config_value(&conn, "future_unknown").as_deref(),
            Some("keep-me")
        );
        // 未选 settings：本机 Settings 原样保留
        for (key, value) in LOCAL_SETTINGS {
            assert_eq!(config_value(&conn, key).as_deref(), Some(value), "{key}");
        }
        // 本机 Excluded 原样写回，包内 Excluded 不出现
        for (key, value) in LOCAL_EXCLUDED {
            assert_eq!(config_value(&conn, key).as_deref(), Some(value), "{key}");
        }
        for key in [
            "auto_claim:1",
            "auto_event:old",
            "auto_event:v2:e",
            "auto_draft_row:7",
        ] {
            assert!(config_value(&conn, key).is_none(), "{key} 不应入本机");
        }
        drop(conn);

        // 未选规则/照片：live 原样，旧代保留
        assert_eq!(live_rules(&rules), rules_before);
        assert_eq!(current_gen(&photos), "gen-old");
        assert_eq!(
            fs::read(photos.join("gen-old/photos/book_1/a.jpg")).unwrap(),
            old_gen_bytes
        );
        no_restore_leftovers(&db, &rules);
        assert!(!db.parent().unwrap().join(".ledger.db.rollback").exists());
    }

    #[test]
    fn ledger_plus_settings_merges_upsert_and_preserves_unselected() {
        let dir = TempDir::new("ledger_settings");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let rules_before = live_rules(&rules);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());

        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Ledger, V5Domain::Settings],
            false,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotApplicable);
        let outcome = attempt.result.unwrap();
        assert!(outcome.ledger_restored);
        assert!(outcome.settings_restored);
        assert!(!outcome.rules_restored);
        assert_eq!(
            outcome.selected_domains,
            vec![V5Domain::Ledger, V5Domain::Settings]
        );
        let conn = Connection::open(&db).unwrap();
        for (key, value) in PKG_SETTINGS {
            assert_eq!(config_value(&conn, key).as_deref(), Some(value), "{key}");
        }
        assert_eq!(config_value(&conn, "dynamic_theme").as_deref(), Some("on"));
        for (key, value) in LOCAL_EXCLUDED {
            assert_eq!(config_value(&conn, key).as_deref(), Some(value), "{key}");
        }
        assert_eq!(config_value(&conn, "current_book_id").as_deref(), Some("1"));
        drop(conn);
        assert_eq!(live_rules(&rules), rules_before);
        assert_eq!(current_gen(&photos), "gen-old");
        no_restore_leftovers(&db, &rules);
    }

    #[test]
    fn ledger_plus_rules_and_all_domains_commit() {
        // ledger + rules（不选 photos/settings）
        let dir = TempDir::new("ledger_rules");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        restore_bundle::write_rollback_incomplete_marker(&rules, "pre", NOW).unwrap();
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Rules],
            false,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome = attempt.result.unwrap();
        assert!(outcome.ledger_restored);
        assert!(outcome.rules_restored);
        assert!(!outcome.settings_restored);
        assert!(!outcome.photos_restored);
        assert!(outcome.rules_safety_copy.is_some());
        assert_eq!(outcome.photos_generation, "gen-old");
        assert_eq!(live_config(&db, "app_language").as_deref(), Some("en"));
        assert_eq!(live_config(&db, "current_book_id").as_deref(), Some("1"));
        assert_eq!(
            live_rules(&rules),
            BTreeMap::from([
                ("auto_overrides.ini".to_string(), RULE_OVERRIDE.to_vec()),
                (
                    format!("subscriptions/{}", pkg_sub_name()),
                    RULE_SUB.to_vec()
                ),
            ])
        );
        assert_eq!(current_gen(&photos), "gen-old");
        no_restore_leftovers(&db, &rules);
        assert!(!db.parent().unwrap().join(".rstar-db").exists());

        // 全选四域：库 + 设置 + 规则 + 照片代
        let dir2 = TempDir::new("all_domains");
        let source2 = dir2.path().join("source.db");
        make_source_db(&source2, 13);
        let (pkg2, _) = write_pkg(
            dir2.path(),
            &source2,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db2 = dir2.path().join("ledger.db");
        make_target_db(&db2, 9);
        let photos2 = dir2.path().join("photos");
        write_gen(&photos2, "gen-old", &["book_1/old_only.jpg"]);
        let rules2 = dir2.path().join("rules");
        write_live_rules(&rules2, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        restore_bundle::write_rollback_incomplete_marker(&rules2, "pre", NOW).unwrap();
        let safety2 = dir2.path().join("safety");
        let stage2 = dir2.path().join("stage");
        let mut slot2 = Some(reopen(&db2).unwrap());
        let preview2 = restore_bundle::inspect_bundle(
            &pkg2,
            Some(PW),
            &stage2,
            slot2.as_ref(),
            Some(&rules2),
            NOW,
        )
        .unwrap();
        let staging2 = ticket_staging(&preview2.ticket);
        let attempt2 = commit_selected(
            &mut slot2,
            &db2,
            &photos2,
            Some(&rules2),
            &safety2,
            &preview2.ticket,
            NOW,
            &[
                V5Domain::Photos,
                V5Domain::Rules,
                V5Domain::Settings,
                V5Domain::Ledger,
            ],
            false,
            None,
        );
        assert_eq!(attempt2.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome2 = attempt2.result.unwrap();
        assert!(outcome2.ledger_restored);
        assert!(outcome2.settings_restored);
        assert!(outcome2.rules_restored);
        assert!(outcome2.photos_restored);
        assert_eq!(
            outcome2.selected_domains,
            vec![
                V5Domain::Ledger,
                V5Domain::Settings,
                V5Domain::Rules,
                V5Domain::Photos
            ]
        );
        let safety_copy = outcome2.safety_copy.unwrap();
        let safety_photos = outcome2.safety_photos.unwrap();
        let safety_rules = outcome2.rules_safety_copy.unwrap();
        assert!(safety_copy.exists());
        assert!(safety_photos.join("photos/book_1/old_only.jpg").exists());
        assert!(safety_rules.exists());
        let new_gen = outcome2.photos_generation.clone();
        assert_ne!(new_gen, "gen-old");
        assert_eq!(current_gen(&photos2), new_gen);
        assert!(!photos2.join("gen-old").exists());
        for key in EMBEDDED_KEYS {
            let rel = crate::backup_package::safe_photo_key(key).unwrap();
            assert_eq!(
                fs::read(photos2.join(&new_gen).join("photos").join(rel)).unwrap(),
                photo_bytes(key),
                "{key}"
            );
        }
        assert!(outcome2.missing_photo_keys.is_empty());
        assert_eq!(outcome2.epoch, 1);
        let conn2 = Connection::open(&db2).unwrap();
        for (key, value) in PKG_SETTINGS {
            assert_eq!(config_value(&conn2, key).as_deref(), Some(value), "{key}");
        }
        assert_eq!(config_value(&conn2, "dynamic_theme").as_deref(), Some("on"));
        assert_eq!(
            config_value(&conn2, "current_book_id").as_deref(),
            Some("1")
        );
        drop(conn2);
        assert_eq!(
            live_rules(&rules2),
            BTreeMap::from([
                ("auto_overrides.ini".to_string(), RULE_OVERRIDE.to_vec()),
                (
                    format!("subscriptions/{}", pkg_sub_name()),
                    RULE_SUB.to_vec()
                ),
            ])
        );
        assert!(!staging2.exists());
        no_restore_leftovers(&db2, &rules2);
    }

    struct RestoreFixture {
        pkg: PathBuf,
        db: PathBuf,
        photos: PathBuf,
        rules: PathBuf,
        safety: PathBuf,
        stage: PathBuf,
        slot: Option<Connection>,
        _dir: TempDir,
    }

    impl RestoreFixture {
        fn new(tag: &str, marker: bool) -> Self {
            let dir = TempDir::new(tag);
            let source = dir.path().join("source.db");
            make_source_db(&source, 13);
            let (pkg, _) = write_pkg(
                dir.path(),
                &source,
                "pkg",
                Some(PW),
                V5PhotosMode::Embedded,
                true,
            );
            let db = dir.path().join("ledger.db");
            make_target_db(&db, 9);
            let photos = dir.path().join("photos");
            write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
            let rules = dir.path().join("rules");
            write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
            if marker {
                restore_bundle::write_rollback_incomplete_marker(&rules, "pre", NOW).unwrap();
            }
            let safety = dir.path().join("safety");
            let stage = dir.path().join("stage");
            let slot = Some(reopen(&db).unwrap());
            Self {
                pkg,
                db,
                photos,
                rules,
                safety,
                stage,
                slot,
                _dir: dir,
            }
        }

        fn preview(&self) -> RestorePreview {
            restore_bundle::inspect_bundle(
                &self.pkg,
                Some(PW),
                &self.stage,
                self.slot.as_ref(),
                Some(&self.rules),
                NOW,
            )
            .unwrap()
        }
    }

    // -----------------------------------------------------------------------
    // 未选 photos：当前代缺图键清单与确认
    // -----------------------------------------------------------------------

    #[test]
    fn ledger_missing_photos_matrix_embedded_and_external() {
        // embedded：明细 + 头像均检查；缺图零副作用、附键清单、可重试/确认
        let dir = TempDir::new("missing_embedded");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        let present: Vec<&str> = EMBEDDED_KEYS
            .iter()
            .copied()
            .filter(|k| {
                !matches!(
                    *k,
                    "book_1/avatar_deleted.png" | "book_1/deleted_only.jpg" | "book_2/c.webp"
                )
            })
            .collect();
        write_gen(&photos, "gen-old", &present);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let rules_before = live_rules(&rules);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let db_before = restore_bundle::file_digest(&db).unwrap();
        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let staging = ticket_staging(&preview.ticket);
        let expected = vec![
            "book_1/avatar_deleted.png".to_string(),
            "book_1/deleted_only.jpg".to_string(),
            "book_2/c.webp".to_string(),
        ];
        let err = attempt_err_code(
            commit_selected(
                &mut slot,
                &db,
                &photos,
                Some(&rules),
                &safety,
                &preview.ticket,
                NOW,
                &[V5Domain::Ledger],
                false,
                None,
            ),
            ERR_PHOTO_MISSING,
        );
        assert_eq!(missing_photo_keys_from_message(&err), expected);
        assert!(staging.exists(), "photo_missing 不得删票/暂存");
        assert_eq!(restore_bundle::file_digest(&db).unwrap(), db_before);
        assert_eq!(current_gen(&photos), "gen-old");
        assert_eq!(live_rules(&rules), rules_before);
        assert!(photo_sync::read_db_epoch(&db).unwrap().is_none());
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());

        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Ledger],
            true,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotApplicable);
        let outcome = attempt.result.unwrap();
        assert_eq!(outcome.missing_photo_keys, expected);
        assert_eq!(current_gen(&photos), "gen-old");
        assert_eq!(outcome.photos_generation, "gen-old");
        let conn = Connection::open(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books ORDER BY id LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
        let tombstone: (i64, i64) = conn
            .query_row(
                "SELECT deleted, COUNT(*) FROM details WHERE id = 102",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(tombstone, (1, 1), "确认缺图不删软删墓碑");
        drop(conn);
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        no_restore_leftovers(&db, &rules);

        // 改选 photos（embedded 全量包）修复缺图：不删票、提交后切新代
        let dir2 = TempDir::new("missing_fix_by_photos");
        let source2 = dir2.path().join("source.db");
        make_source_db(&source2, 13);
        let (pkg2, _) = write_pkg(
            dir2.path(),
            &source2,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db2 = dir2.path().join("ledger.db");
        make_target_db(&db2, 9);
        let photos2 = dir2.path().join("photos");
        let present2: Vec<&str> = EMBEDDED_KEYS
            .iter()
            .copied()
            .filter(|k| *k != "book_2/c.webp")
            .collect();
        write_gen(&photos2, "gen-old", &present2);
        let rules2 = dir2.path().join("rules");
        write_live_rules(&rules2, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety2 = dir2.path().join("safety");
        let stage2 = dir2.path().join("stage");
        let mut slot2 = Some(reopen(&db2).unwrap());
        let preview2 = restore_bundle::inspect_bundle(
            &pkg2,
            Some(PW),
            &stage2,
            slot2.as_ref(),
            Some(&rules2),
            NOW,
        )
        .unwrap();
        let err2 = attempt_err_code(
            commit_selected(
                &mut slot2,
                &db2,
                &photos2,
                Some(&rules2),
                &safety2,
                &preview2.ticket,
                NOW,
                &[V5Domain::Ledger],
                false,
                None,
            ),
            ERR_PHOTO_MISSING,
        );
        assert_eq!(
            missing_photo_keys_from_message(&err2),
            vec!["book_2/c.webp".to_string()]
        );
        let outcome2 = commit_selected(
            &mut slot2,
            &db2,
            &photos2,
            Some(&rules2),
            &safety2,
            &preview2.ticket,
            LATER,
            &[V5Domain::Ledger, V5Domain::Photos],
            false,
            None,
        )
        .result
        .unwrap();
        assert!(outcome2.photos_restored);
        assert!(outcome2.missing_photo_keys.is_empty());
        assert_eq!(current_gen(&photos2), outcome2.photos_generation);
        for key in EMBEDDED_KEYS {
            let rel = crate::backup_package::safe_photo_key(key).unwrap();
            assert_eq!(
                fs::read(
                    photos2
                        .join(&outcome2.photos_generation)
                        .join("photos")
                        .join(rel)
                )
                .unwrap(),
                photo_bytes(key)
            );
        }
        no_restore_leftovers(&db2, &rules2);

        // external_sync：仅明细键（头像缺失不视为缺图）
        let dir3 = TempDir::new("missing_external");
        let source3 = dir3.path().join("source.db");
        make_source_db(&source3, 13);
        let (pkg3, _) = write_pkg(
            dir3.path(),
            &source3,
            "pkg",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let db3 = dir3.path().join("ledger.db");
        make_target_db(&db3, 9);
        let photos3 = dir3.path().join("photos");
        write_gen(&photos3, "gen-old", &DETAIL_KEYS);
        let safety3 = dir3.path().join("safety");
        let stage3 = dir3.path().join("stage");
        let mut slot3 = Some(reopen(&db3).unwrap());
        let preview3 = restore_bundle::inspect_bundle(
            &pkg3,
            None,
            &stage3,
            slot3.as_ref(),
            Some(&dir3.path().join("rules")),
            NOW,
        )
        .unwrap();
        let outcome3 = commit_selected(
            &mut slot3,
            &db3,
            &photos3,
            Some(&dir3.path().join("rules")),
            &safety3,
            &preview3.ticket,
            NOW,
            &[V5Domain::Ledger],
            false,
            None,
        )
        .result
        .unwrap();
        assert!(outcome3.missing_photo_keys.is_empty());
        assert_eq!(current_gen(&photos3), "gen-old");

        // external_sync 缺明细键：拒绝并列出明细键；允许缺失确认后保留当前代
        let dir4 = TempDir::new("missing_external_detail");
        let source4 = dir4.path().join("source.db");
        make_source_db(&source4, 13);
        let (pkg4, _) = write_pkg(
            dir4.path(),
            &source4,
            "pkg",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let db4 = dir4.path().join("ledger.db");
        make_target_db(&db4, 9);
        let photos4 = dir4.path().join("photos");
        let detail_present: Vec<&str> = DETAIL_KEYS
            .iter()
            .copied()
            .filter(|k| *k != "book_2/c.webp")
            .collect();
        write_gen(&photos4, "gen-old", &detail_present);
        let safety4 = dir4.path().join("safety");
        let stage4 = dir4.path().join("stage");
        let mut slot4 = Some(reopen(&db4).unwrap());
        let preview4 = restore_bundle::inspect_bundle(
            &pkg4,
            None,
            &stage4,
            slot4.as_ref(),
            Some(&dir4.path().join("rules")),
            NOW,
        )
        .unwrap();
        let err4 = attempt_err_code(
            commit_selected(
                &mut slot4,
                &db4,
                &photos4,
                Some(&dir4.path().join("rules")),
                &safety4,
                &preview4.ticket,
                NOW,
                &[V5Domain::Ledger],
                false,
                None,
            ),
            ERR_PHOTO_MISSING,
        );
        assert_eq!(
            missing_photo_keys_from_message(&err4),
            vec!["book_2/c.webp".to_string()]
        );
        let outcome4 = commit_selected(
            &mut slot4,
            &db4,
            &photos4,
            Some(&dir4.path().join("rules")),
            &safety4,
            &preview4.ticket,
            LATER,
            &[V5Domain::Ledger],
            true,
            None,
        )
        .result
        .unwrap();
        assert_eq!(
            outcome4.missing_photo_keys,
            vec!["book_2/c.webp".to_string()]
        );
        assert_eq!(current_gen(&photos4), "gen-old");
    }

    // -----------------------------------------------------------------------
    // 迁移确认按选域
    // -----------------------------------------------------------------------

    #[test]
    fn migration_confirmation_only_required_for_ledger_selection() {
        let dir = TempDir::new("migration");
        let source = dir.path().join("source.db");
        make_source_db(&source, 12);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "v12",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());

        // settings-only：不需迁移确认，不迁候选库/不写实体表
        let p1 = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        assert!(p1.migration_required);
        assert_eq!(p1.schema_version, 12);
        assert!(p1.migration_preview.is_some());
        assert!(p1.confirm_token.is_some());
        let o1 = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &p1.ticket,
            NOW,
            &[V5Domain::Settings],
            false,
            None,
        )
        .result
        .unwrap();
        assert!(o1.settings_restored);
        assert!(!o1.ledger_restored);
        let conn = Connection::open(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 9);
        assert_eq!(config_value(&conn, "app_language").as_deref(), Some("zh"));
        drop(conn);
        assert_eq!(live_config(&db, "current_book_id").as_deref(), Some("9"));

        // rules-only：不需迁移确认
        let p2 = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let o2 = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &p2.ticket,
            NOW,
            &[V5Domain::Rules],
            false,
            None,
        )
        .result
        .unwrap();
        assert!(o2.rules_restored);
        assert!(!o2.ledger_restored);
        assert_eq!(live_config(&db, "current_book_id").as_deref(), Some("9"));

        // settings+rules：不需迁移确认
        let p3 = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let o3 = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &p3.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        )
        .result
        .unwrap();
        assert!(o3.settings_restored && o3.rules_restored && !o3.ledger_restored);
        assert_eq!(live_config(&db, "current_book_id").as_deref(), Some("9"));
        let conn = Connection::open(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 9);
        assert_eq!(config_value(&conn, "dynamic_theme").as_deref(), Some("on"));
        drop(conn);

        // ledger：必须匹配 confirm_token 或已 confirm，失败保留票据
        let p4 = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        assert!(p4.migration_required);
        let token = p4.confirm_token.clone().unwrap();
        let staging4 = ticket_staging(&p4.ticket);
        let db_before = restore_bundle::file_digest(&db).unwrap();
        attempt_err_code(
            commit_selected(
                &mut slot,
                &db,
                &photos,
                Some(&rules),
                &safety,
                &p4.ticket,
                NOW,
                &[V5Domain::Ledger],
                false,
                None,
            ),
            "MIGRATION_ERR:confirmation_required",
        );
        assert!(staging4.exists());
        assert_eq!(restore_bundle::file_digest(&db).unwrap(), db_before);
        assert!(photo_sync::read_db_epoch(&db).unwrap().is_none());
        attempt_err_code(
            commit_selected(
                &mut slot,
                &db,
                &photos,
                Some(&rules),
                &safety,
                &p4.ticket,
                NOW,
                &[V5Domain::Ledger],
                false,
                Some("wrong-token"),
            ),
            "MIGRATION_ERR:confirmation_required",
        );
        assert!(staging4.exists());
        let o4 = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &p4.ticket,
            LATER,
            &[V5Domain::Ledger],
            false,
            Some(&token),
        )
        .result
        .unwrap();
        assert!(o4.ledger_restored);
        assert_eq!(o4.epoch, 1);
        let conn = Connection::open(&db).unwrap();
        let version: i32 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, 13, "候选库迁移到当前 schema");
        let book: i64 = conn
            .query_row("SELECT id FROM books ORDER BY id LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
        drop(conn);
        assert!(!staging4.exists());
        no_restore_leftovers(&db, &rules);

        // confirm_restore 标记票据 + 全选四域（含 photos）
        let dir2 = TempDir::new("migration_confirm");
        let source2 = dir2.path().join("source.db");
        make_source_db(&source2, 12);
        let (pkg2, _) = write_pkg(
            dir2.path(),
            &source2,
            "v12",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db2 = dir2.path().join("ledger.db");
        make_target_db(&db2, 9);
        let photos2 = dir2.path().join("photos");
        write_gen(&photos2, "gen-old", &EMBEDDED_KEYS);
        let rules2 = dir2.path().join("rules");
        write_live_rules(&rules2, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety2 = dir2.path().join("safety");
        let stage2 = dir2.path().join("stage");
        let mut slot2 = Some(reopen(&db2).unwrap());
        let p5 = restore_bundle::inspect_bundle(
            &pkg2,
            Some(PW),
            &stage2,
            slot2.as_ref(),
            Some(&rules2),
            NOW,
        )
        .unwrap();
        let token5 = p5.confirm_token.clone().unwrap();
        let err = restore_bundle::confirm_restore(&p5.ticket, "wrong-token")
            .unwrap_err()
            .to_string();
        assert!(err.contains("MIGRATION_ERR:confirmation_required"), "{err}");
        restore_bundle::confirm_restore(&p5.ticket, &token5).unwrap();
        let o5 = commit_selected(
            &mut slot2,
            &db2,
            &photos2,
            Some(&rules2),
            &safety2,
            &p5.ticket,
            NOW,
            &[
                V5Domain::Ledger,
                V5Domain::Settings,
                V5Domain::Rules,
                V5Domain::Photos,
            ],
            false,
            None,
        )
        .result
        .unwrap();
        assert!(
            o5.ledger_restored && o5.settings_restored && o5.rules_restored && o5.photos_restored
        );
        assert_eq!(o5.epoch, 1);
        assert_ne!(current_gen(&photos2), "gen-old");
        no_restore_leftovers(&db2, &rules2);
    }

    // -----------------------------------------------------------------------
    // journal v3 文本/严格解析/v2 兼容
    // -----------------------------------------------------------------------

    #[test]
    fn journal_v3_roundtrip_strict_parse_and_v2_compat() {
        let dir = TempDir::new("journal_parse");
        let path = dir.path().join("v3-swap.txt");
        let swap = Journal::swap(
            "op-1".into(),
            ".ledger.db.rollback-op-1".into(),
            Some("gen-1-op-1".into()),
            Some("gen-0-op-1".into()),
            Some("safe-1.db".into()),
            false,
            None,
        );
        swap.write(&path).unwrap();
        let text = fs::read_to_string(&path).unwrap();
        assert!(text.starts_with("rstar-restore-journal\n"));
        assert!(text.contains("version=3\n"));
        assert!(text.contains("mode=swap\n"));
        let read = Journal::read(&path).unwrap();
        assert_eq!(read, swap);

        let ro_path = dir.path().join("v3-rules-only.txt");
        let op2 = "00000000000000a2";
        let ro = Journal::rules_only(
            op2.into(),
            RulesOnlyPhase::Prepared,
            format!(".restore-rollback-{op2}"),
            None,
        )
        .unwrap();
        ro.write(&ro_path).unwrap();
        let ro_text = fs::read_to_string(&ro_path).unwrap();
        assert!(ro_text.contains("version=3\n"));
        assert!(ro_text.contains("mode=rules_only\n"));
        for forbidden in [
            "new_gen=",
            "old_gen=",
            "safety=",
            "rules_swap=",
            "rules_phase=",
        ] {
            assert!(
                !ro_text.contains(forbidden),
                "rules_only 不应写 {forbidden}"
            );
        }
        assert!(
            !ro_text.lines().any(|l| l.starts_with("rollback=")),
            "rules_only 不应写换库 rollback 字段"
        );
        let ro_read = Journal::read(&ro_path).unwrap();
        assert_eq!(ro_read, ro);
        assert_eq!(ro_read.mode, JournalMode::RulesOnly);
        assert_eq!(ro_read.rules_only_phase, RulesOnlyPhase::Prepared);

        let done_sha = "b".repeat(64);
        let done_prefs = PathBuf::from("staging").join("prefs.json");
        let op3 = "00000000000000a3";
        let done = Journal::rules_only(
            op3.into(),
            RulesOnlyPhase::RulesDone,
            format!(".restore-rollback-{op3}"),
            Some(("v5ticket3", &done_prefs, done_sha.as_str())),
        )
        .unwrap();
        done.write(&ro_path).unwrap();
        let done_read = Journal::read(&ro_path).unwrap();
        assert_eq!(done_read.rules_only_phase, RulesOnlyPhase::RulesDone);
        assert_eq!(done_read.settings_ticket.as_deref(), Some("v5ticket3"));
        assert_eq!(
            done_read.staged_prefs.as_deref(),
            Some(done_prefs.to_string_lossy().as_ref())
        );
        assert_eq!(
            done_read.staged_prefs_sha256.as_deref(),
            Some(done_sha.as_str())
        );
        assert_eq!(done_read, done);

        // v2 文本兼容读取
        let v2_text = "rstar-restore-journal\nversion=2\nop_id=op2\nphase=committed\n\
                       rollback=.ledger.db.rollback-op2\nnew_gen=gen-2-op2\nold_gen=gen-1-op2\n\
                       safety=safe2.db\nrules_swap=0\nrules_phase=none\nrules_rollback=\n";
        let v2_path = dir.path().join("v2.txt");
        fs::write(&v2_path, v2_text).unwrap();
        let v2 = Journal::read(&v2_path).unwrap();
        assert_eq!(v2.version, 2);
        assert_eq!(v2.mode, JournalMode::Swap);
        assert_eq!(v2.phase, Phase::Committed);
        assert!(!v2.rules_swap);
        assert_eq!(v2.op_id, "op2");

        let read_text = |name: &str, text: &str| -> JournalReadError {
            let p = dir.path().join(name);
            fs::write(&p, text).unwrap();
            Journal::read(&p).unwrap_err()
        };
        let ro_extra = read_text(
            "ro_extra.txt",
            "rstar-restore-journal\nversion=3\nmode=rules_only\nop_id=op4\n\
             phase=prepared\nrules_rollback=.restore-rollback-op4\nsettings_ticket=\n\
             staged_prefs=\nstaged_prefs_sha256=\nold_gen=gen-1-op4\n",
        );
        assert!(
            ro_extra
                .message
                .contains("rules_only 恢复日志含换库/未知键"),
            "{}",
            ro_extra.message
        );
        let ro_done_missing = read_text(
            "ro_done_missing.txt",
            "rstar-restore-journal\nversion=3\nmode=rules_only\nop_id=op4\n\
             phase=rules_done\nrules_rollback=.restore-rollback-op4\nsettings_ticket=\n\
             staged_prefs=\nstaged_prefs_sha256=\n",
        );
        assert!(
            ro_done_missing
                .message
                .contains("rules_done 阶段缺 settings 票据/摘要"),
            "{}",
            ro_done_missing.message
        );
        let ro_prepared_settings = read_text(
            "ro_prepared_settings.txt",
            "rstar-restore-journal\nversion=3\nmode=rules_only\nop_id=op4\n\
             phase=prepared\nrules_rollback=.restore-rollback-op4\nsettings_ticket=v5t\n\
             staged_prefs=prefs.json\nstaged_prefs_sha256=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n",
        );
        assert!(
            ro_prepared_settings
                .message
                .contains("prepared/installing 阶段不应带 settings 字段"),
            "{}",
            ro_prepared_settings.message
        );
        let ro_bad_sha = read_text(
            "ro_bad_sha.txt",
            "rstar-restore-journal\nversion=3\nmode=rules_only\nop_id=op4\n\
             phase=rules_done\nrules_rollback=.restore-rollback-op4\nsettings_ticket=v5t\n\
             staged_prefs=prefs.json\nstaged_prefs_sha256=BBBB\n",
        );
        assert!(
            ro_bad_sha.message.contains("staged_prefs_sha256 非法"),
            "{}",
            ro_bad_sha.message
        );
        let ro_bad_op = read_text(
            "ro_bad_op.txt",
            "rstar-restore-journal\nversion=3\nmode=rules_only\nop_id=../escape\n\
             phase=prepared\nrules_rollback=.restore-rollback-0000000000000004\n\
             settings_ticket=\nstaged_prefs=\nstaged_prefs_sha256=\n",
        );
        assert!(
            ro_bad_op.message.contains("op_id 非法"),
            "{}",
            ro_bad_op.message
        );
        assert!(Journal::rules_only(
            "../escape".into(),
            RulesOnlyPhase::Prepared,
            ".restore-rollback-x".into(),
            None
        )
        .is_err());
        let dup = read_text("dup.txt", &format!("{v2_text}op_id=op2\n"));
        assert!(dup.message.contains("键重复"), "{}", dup.message);
        let v3_unknown = read_text(
            "v3_unknown.txt",
            "rstar-restore-journal\nversion=3\nmode=swap\nop_id=op5\nphase=prepared\n\
             rollback=.ledger.db.rollback-op5\nnew_gen=\nold_gen=\nsafety=\n\
             rules_swap=0\nrules_phase=none\nrules_rollback=\nextra=1\n",
        );
        assert!(
            v3_unknown.message.contains("恢复日志未知键"),
            "{}",
            v3_unknown.message
        );
        let unsupported = read_text("v4.txt", &v2_text.replace("version=2", "version=4"));
        assert!(unsupported.unsupported);
        assert!(unsupported.message.contains("restore_journal_unsupported"));

        // 未知版本启动恢复：不写 marker，保留 journal
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let rules = dir.path().join("rules");
        fs::create_dir_all(&rules).unwrap();
        let journal_path = dir.path().join(JOURNAL_FILE);
        fs::write(&journal_path, v2_text.replace("version=2", "version=4")).unwrap();
        let err = restore_bundle::recover_pending_restore_status(
            &db,
            &dir.path().join("photos"),
            Some(&rules),
            reopen,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("restore_journal_unsupported"), "{err}");
        assert!(journal_path.exists());
        assert!(!restore_bundle::rollback_incomplete_marker_present(&rules));
    }

    #[test]
    fn journal_v2_committed_recovery_compat() {
        let dir = TempDir::new("v2_recover");
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        let rules = dir.path().join("rules");
        fs::create_dir_all(&rules).unwrap();
        let journal_path = dir.path().join(JOURNAL_FILE);
        fs::write(
            &journal_path,
            "rstar-restore-journal\nversion=2\nop_id=opv2\nphase=committed\n\
             rollback=.ledger.db.rollback-opv2\nnew_gen=\nold_gen=\nsafety=\n\
             rules_swap=0\nrules_phase=none\nrules_rollback=\n",
        )
        .unwrap();
        let rec =
            restore_bundle::recover_pending_restore_status(&db, &photos, Some(&rules), reopen)
                .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::NotApplicable);
        assert!(!rec.rescue_blocked);
        assert!(!journal_path.exists());
    }

    // -----------------------------------------------------------------------
    // 新增加固与崩溃/前滚/外部挂载覆盖
    // -----------------------------------------------------------------------

    fn old_rules_map() -> BTreeMap<String, Vec<u8>> {
        BTreeMap::from([
            ("auto_overrides.ini".to_string(), OLD_OVERRIDE.to_vec()),
            (
                format!("subscriptions/{}", old_sub_name()),
                OLD_SUB.to_vec(),
            ),
        ])
    }

    fn pkg_rules_map() -> BTreeMap<String, Vec<u8>> {
        BTreeMap::from([
            ("auto_overrides.ini".to_string(), RULE_OVERRIDE.to_vec()),
            (
                format!("subscriptions/{}", pkg_sub_name()),
                RULE_SUB.to_vec(),
            ),
        ])
    }

    fn journal_file(db: &Path) -> PathBuf {
        db.parent().unwrap().join(JOURNAL_FILE)
    }

    fn assert_old_db(db: &Path) {
        let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        let books: Vec<i64> = {
            let mut stmt = conn
                .prepare("SELECT id FROM books WHERE deleted = 0 ORDER BY id")
                .unwrap();
            let rows = stmt.query_map([], |r| r.get::<_, i64>(0)).unwrap();
            rows.map(|r| r.unwrap()).collect()
        };
        assert_eq!(books, vec![9]);
        let amount: i64 = conn
            .query_row(
                "SELECT amount_cents FROM details WHERE deleted = 0 ORDER BY id LIMIT 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(amount, 42);
    }

    fn assert_new_db(db: &Path) {
        let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        let books: Vec<i64> = {
            let mut stmt = conn
                .prepare("SELECT id FROM books WHERE deleted = 0 ORDER BY id")
                .unwrap();
            let rows = stmt.query_map([], |r| r.get::<_, i64>(0)).unwrap();
            rows.map(|r| r.unwrap()).collect()
        };
        assert_eq!(books, vec![1, 2]);
        let amount: i64 = conn
            .query_row("SELECT amount_cents FROM details WHERE id = 100", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(amount, 12345);
    }

    fn assert_configs(db: &Path, pairs: &[(&str, &str)]) {
        let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        for (key, value) in pairs {
            assert_eq!(
                config_value(&conn, key).as_deref(),
                Some(*value),
                "{key} 值不符"
            );
        }
    }

    fn local_settings_state() -> [(&'static str, &'static str); 10] {
        [
            ("app_language", "en"),
            ("custom_reminders", "local-reminders"),
            ("dynamic_theme", "on"),
            ("theme_mode", "light"),
            ("ui_report_preset", "old"),
            ("current_book_id", "9"),
            ("auto_draft:42", "local-draft"),
            ("alipan_token_bundle", "LOCAL-SECRET"),
            ("auto_event:v1:local", "local-v1"),
            ("local_unknown", "keep-local"),
        ]
    }

    fn package_settings_state() -> [(&'static str, &'static str); 5] {
        [
            ("app_language", "zh"),
            ("custom_reminders", "source-reminders"),
            ("theme_mode", "dark"),
            ("ui_report_preset", "trend"),
            ("dynamic_theme", "on"),
        ]
    }

    #[test]
    fn rules_only_crash_points_and_rollback_failure_block() {
        // prepared：live 未动；启动恢复清暂存与 journal。
        let mut fx = RestoreFixture::new("ro_crash_prepared", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let old = old_rules_map();
        let db_digest = restore_bundle::file_digest(&fx.db).unwrap();
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            Some(V5FailPoint::AfterPreparedJournal),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_PREPARED"));
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotChanged);
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("version=3\n"));
        assert!(text.contains("mode=rules_only\n"));
        assert!(text.contains("phase=prepared\n"));
        assert!(!text.contains("new_gen="));
        assert!(!text.contains("old_gen="));
        assert!(!text.contains("safety="));
        assert!(!text.lines().any(|l| l.starts_with("rollback=")));
        assert_eq!(live_rules(&fx.rules), old);
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);
        assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_digest);
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::NotChanged);
        assert!(!rec.rescue_blocked);
        assert_eq!(live_rules(&fx.rules), old);
        no_restore_leftovers(&fx.db, &fx.rules);
        assert!(staging.exists());
        restore_bundle::cancel_restore(&preview.ticket).unwrap();
        assert!(!staging.exists());

        // installing（live 未改）：启动恢复按 rollback 回滚并清理。
        let mut fx = RestoreFixture::new("ro_crash_installing", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            Some(V5FailPoint::AfterInstallingJournal),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_INSTALLING"));
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotChanged);
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("phase=installing\n"));
        assert_eq!(live_rules(&fx.rules), old);
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::RolledBack);
        assert!(!rec.rescue_blocked);
        assert_eq!(live_rules(&fx.rules), old);
        no_restore_leftovers(&fx.db, &fx.rules);
        assert!(staging.exists());
        restore_bundle::cancel_restore(&preview.ticket).unwrap();

        // 规则已写入 live 后崩溃：启动恢复用 rollback 回滚旧规则。
        let mut fx = RestoreFixture::new("ro_crash_installed", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let db_digest = restore_bundle::file_digest(&fx.db).unwrap();
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            Some(V5FailPoint::AfterRulesInstalled),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_RULES_INSTALLED"));
        assert_eq!(
            attempt.rules_outcome,
            RulesRestoreOutcome::RollbackIncomplete
        );
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(fs::read_to_string(journal_file(&fx.db))
            .unwrap()
            .contains("phase=installing\n"));
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::RolledBack);
        assert!(!rec.rescue_blocked);
        assert_eq!(live_rules(&fx.rules), old);
        assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_digest);
        assert_eq!(current_gen(&fx.photos), "gen-old");
        no_restore_leftovers(&fx.db, &fx.rules);
        assert!(staging.exists());
        restore_bundle::cancel_restore(&preview.ticket).unwrap();

        // installing 回滚失败：写标记、保留 journal/rollback/live，二次启动 rescue_blocked。
        let mut fx = RestoreFixture::new("ro_crash_rollback_fail", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            Some(V5FailPoint::AfterRulesInstalled),
        );
        assert!(attempt.result.is_err());
        let rollback_name = rollback_dirs(&fx.rules).pop().unwrap();
        fs::remove_file(fx.rules.join(&rollback_name).join("auto_overrides.ini")).unwrap();
        let new_live = live_rules(&fx.rules);
        assert_eq!(new_live, pkg_rules_map());
        fx.slot = None;
        let err = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        let journal = journal_file(&fx.db);
        assert!(journal.exists());
        assert!(fs::read_to_string(&journal)
            .unwrap()
            .contains("phase=installing\n"));
        assert!(fx.rules.join(&rollback_name).exists());
        assert_eq!(live_rules(&fx.rules), new_live);
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(!rec.recovered);
        assert!(rec.rescue_blocked);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::RollbackIncomplete);
        assert!(journal.exists());
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert!(staging.exists());
    }

    #[test]
    fn rules_only_committed_recovery_and_marker_delete_failure_blocks() {
        // committed 崩溃：启动恢复清暂存/旧副本/journal，保留新 live。
        let mut fx = RestoreFixture::new("ro_committed_crash", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            Some(V5FailPoint::AfterCommittedJournal),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_COMMITTED"));
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::Committed);
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("mode=rules_only\n"));
        assert!(text.contains("phase=committed\n"));
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        no_restore_leftovers(&fx.db, &fx.rules);
        if staging.exists() {
            restore_bundle::cancel_restore(&preview.ticket).unwrap();
        }

        // 删 marker 失败：提交后仍阻断，保留 journal/旧副本/暂存目录，不置有效。
        let mut fx = RestoreFixture::new("ro_marker_delete_fail", false);
        let marker = fx.rules.join(".rollback-incomplete");
        fs::create_dir(&marker).unwrap();
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            false,
            None,
        );
        let err = attempt.result.as_ref().unwrap_err().to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert_eq!(
            attempt.rules_outcome,
            RulesRestoreOutcome::RollbackIncomplete
        );
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(marker.is_dir(), "非普通 marker 不得被删除或覆盖");
        let journal = journal_file(&fx.db);
        assert!(fs::read_to_string(&journal)
            .unwrap()
            .contains("phase=committed\n"));
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        fx.slot = None;
        let err2 = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap_err()
        .to_string();
        assert!(err2.contains(ERR_ROLLBACK_INCOMPLETE), "{err2}");
        assert!(marker.is_dir());
        assert!(journal.exists());
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        // 修复 marker 后恢复可收敛
        fs::remove_dir(&marker).unwrap();
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        no_restore_leftovers(&fx.db, &fx.rules);
    }

    #[test]
    fn settings_rules_rules_done_startup_forward_and_idempotent() {
        let mut fx = RestoreFixture::new("sr_rules_done_recover", true);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let prefs_path = staging.join("prefs.json");
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesDone),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_RULES_DONE"));
        assert_eq!(
            attempt.rules_outcome,
            RulesRestoreOutcome::RollbackIncomplete
        );
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert_configs(&fx.db, &local_settings_state());
        assert!(prefs_path.is_file());
        let sha = format!("{:x}", Sha256::digest(fs::read(&prefs_path).unwrap()));
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("mode=rules_only\n"));
        assert!(text.contains("phase=rules_done\n"));
        assert!(text.contains(&format!("settings_ticket={}\n", preview.ticket)));
        assert!(text.contains(&format!("staged_prefs={}\n", prefs_path.to_string_lossy())));
        assert!(text.contains(&format!("staged_prefs_sha256={sha}\n")));
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(
            &fx.db,
            &[
                ("current_book_id", "9"),
                ("alipan_token_bundle", "LOCAL-SECRET"),
            ],
        );
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(!journal_file(&fx.db).exists());
        assert!(!prefs_path.exists());
        assert!(!restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert_eq!(current_gen(&fx.photos), "gen-old");
        assert!(photo_sync::read_db_epoch(&fx.db).unwrap().is_none());
        no_restore_leftovers(&fx.db, &fx.rules);
        assert!(staging.exists());
        restore_bundle::cancel_restore(&preview.ticket).unwrap();

        // AfterSettingsApplied：settings 已写、journal 仍 rules_done；启动再前滚幂等。
        let mut fx = RestoreFixture::new("sr_after_settings_applied", false);
        let preview = fx.preview();
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterSettingsApplied),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_SETTINGS_APPLIED"));
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(&fx.db, &[("current_book_id", "9")]);
        assert!(fs::read_to_string(journal_file(&fx.db))
            .unwrap()
            .contains("phase=rules_done\n"));
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(&fx.db, &[("current_book_id", "9")]);
        no_restore_leftovers(&fx.db, &fx.rules);
    }

    #[test]
    fn settings_rules_rules_done_same_ticket_retry_resumes() {
        let mut fx = RestoreFixture::new("sr_rules_done_retry", true);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesDone),
        );
        assert!(attempt.result.is_err());
        let retry = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        assert_eq!(retry.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome = retry.result.unwrap();
        assert!(outcome.settings_restored);
        assert!(outcome.rules_restored);
        assert!(!outcome.ledger_restored);
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(&fx.db, &[("current_book_id", "9")]);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        no_restore_leftovers(&fx.db, &fx.rules);
    }

    #[test]
    fn settings_rules_rules_done_staged_missing_or_tampered_blocks() {
        for tamper in ["missing", "tampered"] {
            let mut fx = RestoreFixture::new(&format!("sr_stage_{tamper}"), false);
            let preview = fx.preview();
            let staging = ticket_staging(&preview.ticket);
            let prefs_path = staging.join("prefs.json");
            let attempt = commit_selected_crash(
                &mut fx.slot,
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                &fx.safety,
                &preview.ticket,
                NOW,
                &[V5Domain::Settings, V5Domain::Rules],
                Some(V5FailPoint::AfterRulesDone),
            );
            assert!(attempt.result.is_err());
            if tamper == "missing" {
                fs::remove_file(&prefs_path).unwrap();
            } else {
                fs::write(
                    &prefs_path,
                    br#"{"format":"rstar-settings-v1","version":1,"prefs":{"theme_mode":"tampered"}}"#,
                )
                .unwrap();
            }
            fx.slot = None;
            let err = restore_bundle::recover_pending_restore_status(
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                reopen,
            )
            .unwrap_err()
            .to_string();
            assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{tamper}: {err}");
            assert!(restore_bundle::rollback_incomplete_marker_present(
                &fx.rules
            ));
            let journal = journal_file(&fx.db);
            assert!(fs::read_to_string(&journal)
                .unwrap()
                .contains("phase=rules_done\n"));
            assert_eq!(live_rules(&fx.rules), pkg_rules_map());
            assert_configs(&fx.db, &local_settings_state());
            assert_eq!(rollback_dirs(&fx.rules).len(), 1);
            assert_eq!(new_dirs(&fx.rules).len(), 1);
            let err2 = restore_bundle::recover_pending_restore_status(
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                reopen,
            )
            .unwrap_err()
            .to_string();
            assert!(err2.contains(ERR_ROLLBACK_INCOMPLETE), "{tamper}: {err2}");
            assert!(journal.exists());
            assert!(restore_bundle::rollback_incomplete_marker_present(
                &fx.rules
            ));
        }
    }

    #[test]
    fn settings_rules_rules_done_forward_tx_failure_blocks_then_retries() {
        let mut fx = RestoreFixture::new("sr_forward_fail", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesDone),
        );
        assert!(attempt.result.is_err());
        fx.slot = None;
        let conn = Connection::open(&fx.db).unwrap();
        conn.execute_batch(
            "CREATE TRIGGER v5_abort_forward BEFORE UPDATE ON configs
             WHEN NEW.key = 'theme_mode'
             BEGIN SELECT RAISE(ABORT, 'injected_forward_failure'); END;",
        )
        .unwrap();
        drop(conn);
        let err = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert!(err.contains("injected_forward_failure"), "{err}");
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        let journal = journal_file(&fx.db);
        assert!(fs::read_to_string(&journal)
            .unwrap()
            .contains("phase=rules_done\n"));
        assert_configs(&fx.db, &local_settings_state());
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        let conn = Connection::open(&fx.db).unwrap();
        conn.execute_batch("DROP TRIGGER v5_abort_forward;")
            .unwrap();
        drop(conn);
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(&fx.db, &[("current_book_id", "9")]);
        assert!(!journal.exists());
        assert!(!restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        no_restore_leftovers(&fx.db, &fx.rules);
        if staging.exists() {
            restore_bundle::cancel_restore(&preview.ticket).unwrap();
        }
    }

    #[test]
    fn ledger_swap_v3_crash_points_rollback_and_commit_recovery() {
        // prepared 崩溃：DB/规则/照片代均未动；启动恢复清理规则暂存与 journal。
        let mut fx = RestoreFixture::new("ledger_v3_prepared", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let old = old_rules_map();
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Rules],
            Some(V5FailPoint::AfterPreparedJournal),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_PREPARED"));
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("version=3\n"));
        assert!(text.contains("mode=swap\n"));
        assert!(text.contains("phase=prepared\n"));
        assert!(text.contains("rules_swap=1\n"));
        assert!(text.contains("rules_phase=old_snapshot_ready\n"));
        assert_old_db(&fx.db);
        assert_eq!(live_rules(&fx.rules), old);
        assert_eq!(current_gen(&fx.photos), "gen-old");
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::NotChanged);
        assert!(!rec.rescue_blocked);
        assert_old_db(&fx.db);
        assert_eq!(live_rules(&fx.rules), old);
        assert_eq!(current_gen(&fx.photos), "gen-old");
        no_restore_leftovers(&fx.db, &fx.rules);
        if staging.exists() {
            restore_bundle::cancel_restore(&preview.ticket).unwrap();
        }

        // db_swapped 崩溃（规则尚未安装）：启动恢复回滚旧库/旧代/旧规则。
        let mut fx = RestoreFixture::new("ledger_v3_db_swapped", false);
        let preview = fx.preview();
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Rules],
            Some(V5FailPoint::AfterDbSwapped),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_DB_SWAPPED"));
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("phase=db_swapped\n"));
        assert!(text.contains("rules_phase=old_snapshot_ready\n"));
        assert_new_db(&fx.db);
        assert_eq!(live_rules(&fx.rules), old);
        let rollback_name = format!(".ledger.db.rollback-{}", short(&preview.ticket));
        assert!(fx.db.parent().unwrap().join(&rollback_name).is_file());
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::NotChanged);
        assert!(!rec.rescue_blocked);
        assert_old_db(&fx.db);
        assert!(!fx.db.parent().unwrap().join(&rollback_name).exists());
        assert_eq!(live_rules(&fx.rules), old);
        assert_eq!(current_gen(&fx.photos), "gen-old");
        no_restore_leftovers(&fx.db, &fx.rules);

        // 规则已安装后崩溃（journal 停在 db_swapped + installing_new）：回滚旧规则与旧库。
        let mut fx = RestoreFixture::new("ledger_v3_rules_installed", false);
        let preview = fx.preview();
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesInstalled),
        );
        assert!(attempt.result.is_err());
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("phase=db_swapped\n"));
        assert!(text.contains("rules_phase=installing_new\n"));
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert_new_db(&fx.db);
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::RolledBack);
        assert!(!rec.rescue_blocked);
        assert_old_db(&fx.db);
        assert_eq!(live_rules(&fx.rules), old);
        assert_eq!(current_gen(&fx.photos), "gen-old");
        no_restore_leftovers(&fx.db, &fx.rules);

        // committed 崩溃（含 rules + settings，预置 marker）：启动收敛新库/新规则并清 marker。
        let mut fx = RestoreFixture::new("ledger_v3_committed", true);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterCommittedJournal),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_COMMITTED"));
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::Committed);
        let text = fs::read_to_string(journal_file(&fx.db)).unwrap();
        assert!(text.contains("phase=committed\n"));
        assert!(text.contains("rules_phase=committed\n"));
        assert_new_db(&fx.db);
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(
            &fx.db,
            &[
                ("current_book_id", "1"),
                ("alipan_token_bundle", "LOCAL-SECRET"),
            ],
        );
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_new_db(&fx.db);
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(&fx.db, &[("current_book_id", "1")]);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(!restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert_eq!(current_gen(&fx.photos), "gen-old");
        no_restore_leftovers(&fx.db, &fx.rules);
        assert_eq!(photo_sync::read_db_epoch(&fx.db).unwrap().unwrap().epoch, 1);
        if staging.exists() {
            restore_bundle::cancel_restore(&preview.ticket).unwrap();
        }
    }

    #[test]
    fn ledger_rules_marker_delete_failure_blocks_and_recovers_after_fix() {
        let mut fx = RestoreFixture::new("ledger_marker_delete_fail", false);
        let marker = fx.rules.join(".rollback-incomplete");
        fs::create_dir(&marker).unwrap();
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Rules],
            false,
            None,
        );
        let err = attempt.result.as_ref().unwrap_err().to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert_eq!(
            attempt.rules_outcome,
            RulesRestoreOutcome::RollbackIncomplete
        );
        assert_new_db(&fx.db);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        let journal = journal_file(&fx.db);
        let text = fs::read_to_string(&journal).unwrap();
        assert!(text.contains("phase=committed\n"));
        assert!(text.contains("rules_phase=committed\n"));
        let rollback_name = format!(".ledger.db.rollback-{}", short(&preview.ticket));
        assert!(fx.db.parent().unwrap().join(&rollback_name).is_file());
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert!(marker.is_dir());
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        fx.slot = None;
        let err2 = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap_err()
        .to_string();
        assert!(err2.contains(ERR_ROLLBACK_INCOMPLETE), "{err2}");
        assert!(journal.exists());
        assert!(fx.db.parent().unwrap().join(&rollback_name).exists());
        assert!(marker.is_dir());
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        fs::remove_dir(&marker).unwrap();
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_new_db(&fx.db);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        no_restore_leftovers(&fx.db, &fx.rules);
    }

    fn manifest_item_raw(key: &str, sha: &str, size: i64, extra: &str) -> String {
        format!("{{\"key\":\"{key}\",\"sha256\":\"{sha}\",\"size\":{size}{extra}}}")
    }

    fn manifest_item(key: &str, bytes: &[u8]) -> String {
        let sha = format!("{:x}", Sha256::digest(bytes));
        let size = i64::try_from(bytes.len()).unwrap();
        manifest_item_raw(key, &sha, size, "")
    }

    fn shared_manifest_doc(items: &[String], extra_top: &str) -> String {
        format!(
            "{{\"format\":\"rstar-photo-manifest/v1\",\"manifest_version\":1,\
             \"created_ms\":1700000000000,\"device_id\":\"synthetic\",\"photos\":[{}]{extra_top}}}",
            items.join(",")
        )
    }

    fn detail_manifest_items() -> Vec<String> {
        DETAIL_KEYS
            .iter()
            .map(|k| manifest_item(k, &photo_bytes(k)))
            .collect()
    }

    fn write_external_staging(staging: &Path, keys: &[&str]) {
        for key in keys {
            write_key_file(&staging.join("photos"), key, &photo_bytes(key));
        }
    }

    fn attach_expect_err(
        ticket: &str,
        photos_dir: &Path,
        manifest: &Path,
        allow_missing: bool,
        code: &str,
    ) -> String {
        let err = attach_external_photos(ticket, photos_dir, manifest, allow_missing, LATER)
            .unwrap_err()
            .to_string();
        assert!(err.contains(code), "expected `{code}`, got `{err}`");
        err
    }

    #[cfg(windows)]
    fn try_symlink_dir(target: &Path, link: &Path) -> bool {
        std::os::windows::fs::symlink_dir(target, link).is_ok()
    }

    #[cfg(not(windows))]
    fn try_symlink_dir(target: &Path, link: &Path) -> bool {
        std::os::unix::fs::symlink(target, link).is_ok()
    }

    #[cfg(windows)]
    fn try_symlink_file(target: &Path, link: &Path) -> bool {
        std::os::windows::fs::symlink_file(target, link).is_ok()
    }

    #[cfg(not(windows))]
    fn try_symlink_file(target: &Path, link: &Path) -> bool {
        std::os::unix::fs::symlink(target, link).is_ok()
    }

    #[test]
    fn external_attach_layout_validation_failures_preserve_ticket_and_state() {
        let dir = TempDir::new("ext_attach");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &DETAIL_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let stage = dir.path().join("stage");
        let slot = Some(reopen(&db).unwrap());
        let preview =
            restore_bundle::inspect_bundle(&pkg, None, &stage, slot.as_ref(), Some(&rules), NOW)
                .unwrap();
        assert_eq!(preview.photos_mode, V5PhotosMode::ExternalSync);
        let ticket = &preview.ticket;
        let staging = ticket_staging(ticket);
        let photos_dir = staging.join("photos");
        let manifest_path = staging.join("manifest.json");

        write_external_staging(&staging, &DETAIL_KEYS);
        let valid_items = detail_manifest_items();
        fs::write(&manifest_path, shared_manifest_doc(&valid_items, "")).unwrap();
        let ok = attach_external_photos(ticket, &photos_dir, &manifest_path, false, NOW).unwrap();
        assert_eq!(ok.matched_count, 4);
        assert!(ok.missing_photo_keys.is_empty());
        assert_eq!(
            ok.photo_key_set_sha256,
            backup_v5::photo_key_set_sha256(DETAIL_KEYS)
        );
        assert_eq!(ok.photo_key_set_sha256, preview.photo_key_set_sha256);
        assert_eq!(external_attach_state(ticket).unwrap(), Some(ok.clone()));
        let mut last_ok = ok.clone();

        // 缺图：返回可重试 photo_missing 清单，保留票据/状态/暂存。
        let missing_key = "book_2/c.webp";
        fs::remove_file(photos_dir.join("book_2/c.webp")).unwrap();
        let err = attach_expect_err(
            ticket,
            &photos_dir,
            &manifest_path,
            false,
            ERR_PHOTO_MISSING,
        );
        assert_eq!(
            missing_photo_keys_from_message(&err),
            vec![missing_key.to_string()]
        );
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(last_ok.clone())
        );
        assert!(lookup_v5_ticket(ticket).is_ok());
        assert!(staging.exists());
        // 允许缺失后挂载成功并记录 missing（不改票/不删文件）。
        let partial =
            attach_external_photos(ticket, &photos_dir, &manifest_path, true, LATER).unwrap();
        assert_eq!(partial.matched_count, 3);
        assert_eq!(partial.missing_photo_keys, vec![missing_key.to_string()]);
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(partial.clone())
        );
        last_ok = partial;
        write_key_file(&photos_dir, missing_key, &photo_bytes(missing_key));

        // 大小 / SHA 不符：checksum_mismatch，保留既有成功状态。
        let mut items = valid_items.clone();
        items[0] = manifest_item_raw("book_1/a.jpg", &"0".repeat(64), 10, "");
        fs::write(&manifest_path, shared_manifest_doc(&items, "")).unwrap();
        attach_expect_err(
            ticket,
            &photos_dir,
            &manifest_path,
            false,
            "checksum_mismatch",
        );
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(last_ok.clone())
        );
        let mut items = valid_items.clone();
        let correct_sha = format!("{:x}", Sha256::digest(photo_bytes("book_1/a.jpg")));
        items[0] = manifest_item_raw(
            "book_1/a.jpg",
            &correct_sha,
            i64::try_from(photo_bytes("book_1/a.jpg").len()).unwrap() + 1,
            "",
        );
        fs::write(&manifest_path, shared_manifest_doc(&items, "")).unwrap();
        attach_expect_err(
            ticket,
            &photos_dir,
            &manifest_path,
            false,
            "checksum_mismatch",
        );
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(last_ok.clone())
        );

        // 畸形 / 重复字段 / Float / u64 溢出 / 负 size / 非法键 / 重复键。
        let bad_manifests = vec![
            ("{not-json".to_string(), "严格 JSON"),
            (
                shared_manifest_doc(&valid_items, ",\"format\":\"rstar-photo-manifest/v1\""),
                "严格 JSON",
            ),
            (
                shared_manifest_doc(&valid_items, "")
                    .replace("\"manifest_version\":1", "\"manifest_version\":1.0"),
                "浮点",
            ),
            (
                shared_manifest_doc(&valid_items, "").replace(
                    &format!("\"size\":{}", photo_bytes("book_1/a.jpg").len()),
                    "\"size\":18446744073709551616",
                ),
                "严格 JSON",
            ),
            (
                shared_manifest_doc(&valid_items, "").replace(
                    &format!("\"size\":{}", photo_bytes("book_1/a.jpg").len()),
                    "\"size\":9223372036854775807",
                ),
                "size 非法",
            ),
            (
                shared_manifest_doc(&valid_items, "").replace(
                    &format!("\"size\":{}", photo_bytes("book_1/a.jpg").len()),
                    "\"size\":-1",
                ),
                "size 非法",
            ),
            (
                shared_manifest_doc(
                    &valid_items
                        .iter()
                        .enumerate()
                        .map(|(i, item)| {
                            if i == 0 {
                                item.replace("book_1/a.jpg", "../evil.jpg")
                            } else {
                                item.clone()
                            }
                        })
                        .collect::<Vec<_>>(),
                    "",
                ),
                "键非法",
            ),
            (
                shared_manifest_doc(
                    &{
                        let mut dup = valid_items.clone();
                        dup.push(valid_items[0].clone());
                        dup
                    },
                    "",
                ),
                "键重复",
            ),
        ];
        for (text, expected) in bad_manifests {
            fs::write(&manifest_path, &text).unwrap();
            let err = attach_expect_err(
                ticket,
                &photos_dir,
                &manifest_path,
                false,
                ERR_INVALID_PHOTO_MANIFEST,
            );
            assert!(err.contains(expected), "expected `{expected}` in `{err}`");
            assert_eq!(
                external_attach_state(ticket).unwrap(),
                Some(last_ok.clone())
            );
        }
        // 恢复合法 manifest；多余顶层键与多余照片键忽略。
        let mut with_extra = valid_items.clone();
        with_extra.push(manifest_item("book_9/extra.jpg", b"extra-unreferenced"));
        fs::write(
            &manifest_path,
            shared_manifest_doc(&with_extra, ",\"future\":true"),
        )
        .unwrap();
        let extra_ok =
            attach_external_photos(ticket, &photos_dir, &manifest_path, false, LATER).unwrap();
        assert_eq!(extra_ok.matched_count, 4);
        assert!(extra_ok.missing_photo_keys.is_empty());
        last_ok = extra_ok;
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(last_ok.clone())
        );
        fs::write(&manifest_path, shared_manifest_doc(&valid_items, "")).unwrap();

        // 缺 manifest：invalid_photo_manifest；保留状态。
        fs::remove_file(&manifest_path).unwrap();
        attach_expect_err(
            ticket,
            &photos_dir,
            &manifest_path,
            false,
            ERR_INVALID_PHOTO_MANIFEST,
        );
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(last_ok.clone())
        );
        fs::write(&manifest_path, shared_manifest_doc(&valid_items, "")).unwrap();

        // 显式路径含 `..` 或不在票据私有 staging：unsafe_path。
        let dotted_photos = staging.join("photos").join("..").join("photos");
        attach_expect_err(ticket, &dotted_photos, &manifest_path, false, "unsafe_path");
        let dotted_manifest = staging.join("photos").join("..").join("manifest.json");
        attach_expect_err(ticket, &photos_dir, &dotted_manifest, false, "unsafe_path");
        let other = dir.path().join("other-external");
        fs::create_dir_all(other.join("photos")).unwrap();
        fs::write(
            other.join("manifest.json"),
            shared_manifest_doc(&valid_items, ""),
        )
        .unwrap();
        attach_expect_err(
            ticket,
            &other.join("photos"),
            &other.join("manifest.json"),
            false,
            "unsafe_path",
        );
        attach_expect_err(
            ticket,
            &staging.join("no-such-photos"),
            &manifest_path,
            false,
            "unsafe_path",
        );
        // 类型不符：photos_dir 是文件，manifest_path 是目录。
        attach_expect_err(ticket, &manifest_path, &manifest_path, false, "unsafe_path");
        fs::remove_file(&manifest_path).unwrap();
        fs::create_dir(&manifest_path).unwrap();
        attach_expect_err(ticket, &photos_dir, &manifest_path, false, "unsafe_path");
        fs::remove_dir(&manifest_path).unwrap();
        fs::write(&manifest_path, shared_manifest_doc(&valid_items, "")).unwrap();
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(last_ok.clone())
        );
        assert!(lookup_v5_ticket(ticket).is_ok());

        // symlink（OS 允许时）：photos_dir、父目录、照片文件均拒为 unsafe_path。
        let link_photos = staging.join("photos-link");
        if try_symlink_dir(&photos_dir, &link_photos) {
            attach_expect_err(ticket, &link_photos, &manifest_path, false, "unsafe_path");
            let _ = fs::remove_dir(&link_photos);
            let _ = fs::remove_file(&link_photos);
        }
        let real_book_dir = photos_dir.join("book_1-real");
        let book_dir = photos_dir.join("book_1");
        fs::rename(&book_dir, &real_book_dir).unwrap();
        if try_symlink_dir(&real_book_dir, &book_dir) {
            attach_expect_err(ticket, &photos_dir, &manifest_path, false, "unsafe_path");
            let _ = fs::remove_dir(&book_dir);
            let _ = fs::remove_file(&book_dir);
        }
        if book_dir.exists() {
            let _ = fs::remove_dir(&book_dir);
            let _ = fs::remove_file(&book_dir);
        }
        fs::rename(&real_book_dir, &book_dir).unwrap();
        let b_path = photos_dir.join("book_1/b.png");
        let outside_b = staging.join("outside-b.png");
        fs::write(&outside_b, photo_bytes("book_1/b.png")).unwrap();
        fs::remove_file(&b_path).unwrap();
        let was_symlink = try_symlink_file(&outside_b, &b_path);
        if was_symlink {
            attach_expect_err(ticket, &photos_dir, &manifest_path, false, "unsafe_path");
            let _ = fs::remove_file(&b_path);
        }
        let _ = fs::remove_file(&outside_b);
        write_key_file(&photos_dir, "book_1/b.png", &photo_bytes("book_1/b.png"));
        assert_eq!(
            external_attach_state(ticket).unwrap(),
            Some(last_ok.clone())
        );
        assert!(lookup_v5_ticket(ticket).is_ok());
        assert_eq!(
            external_photo_keys(ticket, NOW).unwrap(),
            DETAIL_KEYS
                .iter()
                .map(|s| (*s).to_string())
                .collect::<Vec<_>>()
        );

        // 暂存内符号链接别名指向同一目录也拒绝（不因 canonicalize 相同而放行）。
        let alias_root = staging.join("alias-root");
        if try_symlink_dir(&staging, &alias_root) {
            attach_expect_err(
                ticket,
                &alias_root.join("photos"),
                &alias_root.join("manifest.json"),
                false,
                "unsafe_path",
            );
            let _ = fs::remove_dir(&alias_root);
            let _ = fs::remove_file(&alias_root);
        }

        // 取消清理暂存并使票据失效；迟到 attach 拒绝。
        restore_bundle::cancel_restore(ticket).unwrap();
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(ticket).is_err());
        let late = attach_external_photos(ticket, &photos_dir, &manifest_path, false, LATER)
            .unwrap_err()
            .to_string();
        assert!(late.contains(ERR_RESTORE_TICKET_INVALID), "{late}");
        let _ = fs::remove_dir_all(&other);
    }

    #[test]
    fn external_attach_commit_and_expired_cleanup() {
        // 成功挂载后选 ledger+photos：复制已验证外部照片到新代并切 CURRENT。
        let dir = TempDir::new("ext_commit");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &DETAIL_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let preview =
            restore_bundle::inspect_bundle(&pkg, None, &stage, slot.as_ref(), Some(&rules), NOW)
                .unwrap();
        let ticket = preview.ticket.clone();
        let staging = ticket_staging(&ticket);
        write_external_staging(&staging, &DETAIL_KEYS);
        fs::write(
            staging.join("manifest.json"),
            shared_manifest_doc(&detail_manifest_items(), ""),
        )
        .unwrap();
        let attached = attach_external_photos(
            &ticket,
            &staging.join("photos"),
            &staging.join("manifest.json"),
            false,
            NOW,
        )
        .unwrap();
        assert_eq!(attached.matched_count, 4);
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Photos],
            false,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotApplicable);
        let outcome = attempt.result.unwrap();
        assert!(outcome.ledger_restored);
        assert!(outcome.photos_restored);
        assert!(!outcome.rules_restored);
        assert!(outcome.missing_photo_keys.is_empty());
        assert!(outcome.photos_generation.starts_with("gen-"));
        assert_eq!(current_gen(&photos), outcome.photos_generation);
        for key in DETAIL_KEYS {
            let rel = backup_package::safe_photo_key(key).unwrap();
            assert_eq!(
                fs::read(
                    photos
                        .join(&outcome.photos_generation)
                        .join("photos")
                        .join(rel)
                )
                .unwrap(),
                photo_bytes(key)
            );
        }
        assert!(!photos.join("gen-old").exists());
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&ticket).is_err());
        assert_new_db(&db);
        assert_eq!(live_rules(&rules), old_rules_map());
        let epoch = photo_sync::read_db_epoch(&db).unwrap().unwrap();
        assert_eq!(epoch.epoch, 1);
        assert_eq!(epoch.at_ms, NOW);
        no_restore_leftovers(&db, &rules);

        // 允许缺失后提交：只复制已验证存在的 3 张，缺失键写入 outcome。
        let dir2 = TempDir::new("ext_commit_missing");
        let source2 = dir2.path().join("source.db");
        make_source_db(&source2, 13);
        let (pkg2, _) = write_pkg(
            dir2.path(),
            &source2,
            "pkg",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let db2 = dir2.path().join("ledger.db");
        make_target_db(&db2, 9);
        let photos2 = dir2.path().join("photos");
        write_gen(&photos2, "gen-old", &DETAIL_KEYS);
        let rules2 = dir2.path().join("rules");
        write_live_rules(&rules2, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety2 = dir2.path().join("safety");
        let stage2 = dir2.path().join("stage");
        let mut slot2 = Some(reopen(&db2).unwrap());
        let preview2 = restore_bundle::inspect_bundle(
            &pkg2,
            None,
            &stage2,
            slot2.as_ref(),
            Some(&rules2),
            NOW,
        )
        .unwrap();
        let ticket2 = preview2.ticket.clone();
        let staging2 = ticket_staging(&ticket2);
        let present_keys: Vec<&str> = DETAIL_KEYS
            .iter()
            .copied()
            .filter(|k| *k != "book_2/c.webp")
            .collect();
        write_external_staging(&staging2, &present_keys);
        fs::write(
            staging2.join("manifest.json"),
            shared_manifest_doc(&detail_manifest_items(), ""),
        )
        .unwrap();
        let err = attach_expect_err(
            &ticket2,
            &staging2.join("photos"),
            &staging2.join("manifest.json"),
            false,
            ERR_PHOTO_MISSING,
        );
        assert_eq!(
            missing_photo_keys_from_message(&err),
            vec!["book_2/c.webp".to_string()]
        );
        let partial = attach_external_photos(
            &ticket2,
            &staging2.join("photos"),
            &staging2.join("manifest.json"),
            true,
            NOW,
        )
        .unwrap();
        assert_eq!(partial.matched_count, 3);
        assert_eq!(
            partial.missing_photo_keys,
            vec!["book_2/c.webp".to_string()]
        );
        let outcome2 = commit_selected(
            &mut slot2,
            &db2,
            &photos2,
            Some(&rules2),
            &safety2,
            &ticket2,
            NOW,
            &[V5Domain::Ledger, V5Domain::Photos],
            true,
            None,
        )
        .result
        .unwrap();
        assert!(outcome2.ledger_restored);
        assert!(outcome2.photos_restored);
        assert_eq!(
            outcome2.missing_photo_keys,
            vec!["book_2/c.webp".to_string()]
        );
        assert_eq!(current_gen(&photos2), outcome2.photos_generation);
        for key in present_keys {
            let rel = backup_package::safe_photo_key(key).unwrap();
            assert_eq!(
                fs::read(
                    photos2
                        .join(&outcome2.photos_generation)
                        .join("photos")
                        .join(rel)
                )
                .unwrap(),
                photo_bytes(key)
            );
        }
        assert!(!photos2
            .join(&outcome2.photos_generation)
            .join("photos/book_2/c.webp")
            .exists());
        assert!(!photos2.join("gen-old").exists());
        assert!(!staging2.exists());
        assert_new_db(&db2);
        no_restore_leftovers(&db2, &rules2);

        // 过期：清理暂存、票据失效；迟到 attach 返回 restore_ticket_invalid。
        let dir3 = TempDir::new("ext_expired");
        let source3 = dir3.path().join("source.db");
        make_source_db(&source3, 13);
        let (pkg3, _) = write_pkg(
            dir3.path(),
            &source3,
            "pkg",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let db3 = dir3.path().join("ledger.db");
        make_target_db(&db3, 9);
        let photos3 = dir3.path().join("photos");
        write_gen(&photos3, "gen-old", &DETAIL_KEYS);
        let rules3 = dir3.path().join("rules");
        write_live_rules(&rules3, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let stage3 = dir3.path().join("stage");
        let slot3 = Some(reopen(&db3).unwrap());
        let preview3 = restore_bundle::inspect_bundle(
            &pkg3,
            None,
            &stage3,
            slot3.as_ref(),
            Some(&rules3),
            NOW,
        )
        .unwrap();
        let ticket3 = preview3.ticket.clone();
        let staging3 = ticket_staging(&ticket3);
        let err = attach_external_photos(
            &ticket3,
            &staging3.join("photos"),
            &staging3.join("manifest.json"),
            false,
            EXPIRED,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains(ERR_RESTORE_TICKET_EXPIRED), "{err}");
        assert!(!staging3.exists());
        assert!(lookup_v5_ticket(&ticket3).is_err());
        assert!(external_attach_state(&ticket3).is_err());
        let err2 = attach_external_photos(
            &ticket3,
            &staging3.join("photos"),
            &staging3.join("manifest.json"),
            false,
            LATER,
        )
        .unwrap_err()
        .to_string();
        assert!(err2.contains(ERR_RESTORE_TICKET_INVALID), "{err2}");
    }

    #[test]
    fn external_terminal_commit_failure_cleans_ticket_and_staging() {
        let dir = TempDir::new("ext_terminal_fail");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            None,
            V5PhotosMode::ExternalSync,
            false,
        );
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &DETAIL_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let db_before = restore_bundle::file_digest(&db).unwrap();
        let preview =
            restore_bundle::inspect_bundle(&pkg, None, &stage, slot.as_ref(), Some(&rules), NOW)
                .unwrap();
        let ticket = preview.ticket.clone();
        let staging = ticket_staging(&ticket);
        write_external_staging(&staging, &DETAIL_KEYS);
        fs::write(
            staging.join("manifest.json"),
            shared_manifest_doc(&detail_manifest_items(), ""),
        )
        .unwrap();
        attach_external_photos(
            &ticket,
            &staging.join("photos"),
            &staging.join("manifest.json"),
            false,
            NOW,
        )
        .unwrap();

        // 暂存账本被篡改：终态 preview_changed，清理票据与整个外部暂存。
        let mut file = OpenOptions::new()
            .append(true)
            .open(staging.join("db.sqlite"))
            .unwrap();
        file.write_all(b"tampered").unwrap();
        drop(file);
        let err = attempt_err_code(
            commit_selected(
                &mut slot,
                &db,
                &photos,
                Some(&rules),
                &safety,
                &ticket,
                NOW,
                &[V5Domain::Ledger, V5Domain::Photos],
                false,
                None,
            ),
            "preview_changed",
        );
        assert!(err.contains("preview_changed"), "{err}");
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&ticket).is_err());
        assert!(external_attach_state(&ticket).is_err());
        assert_eq!(restore_bundle::file_digest(&db).unwrap(), db_before);
        assert_eq!(current_gen(&photos), "gen-old");
        assert_eq!(live_rules(&rules), old_rules_map());
        assert!(photo_sync::read_db_epoch(&db).unwrap().is_none());
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
    }

    #[test]
    fn legacy_v4_package_dispatch_defaults_and_roundtrip() {
        let dir = TempDir::new("legacy_v4_dispatch");
        let source = dir.path().join("legacy.db");
        {
            let conn = Connection::open(&source).unwrap();
            crate::apply_pragmas(&conn, false).unwrap();
            crate::migrate::migrate(&conn).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
                 INSERT INTO books(id, name, deleted) VALUES (1, '旧格式账本', 0);
                 INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id, deleted)
                     VALUES (100, 1, 0, 1000, 321, 0, 0);",
            )
            .unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        let pkg = dir.path().join("legacy-v4.rstar");
        backup_package::write_package(&source, &[], &RuleInput::empty(), &pkg, None, CREATED)
            .unwrap();
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        fs::create_dir_all(photos.join("gen-old/photos")).unwrap();
        restore_bundle::write_current(&photos, "gen-old").unwrap();
        let rules = dir.path().join("rules");
        fs::create_dir_all(&rules).unwrap();
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let preview =
            restore_bundle::inspect_bundle(&pkg, None, &stage, slot.as_ref(), Some(&rules), NOW);
        // 旧 v4 明文包不带口令也可分派到旧解析路径。
        let preview = preview.unwrap();
        assert_eq!(preview.format_version, 4);
        assert_eq!(preview.photos_mode, V5PhotosMode::Embedded);
        assert!(!preview.domain_selection_supported);
        assert!(!preview.external_photo_manifest_required);
        assert_eq!(preview.photo_manifest_version, 0);
        assert_eq!(preview.photo_key_set_sha256, "");
        assert!(preview.external_staging_dir.is_none());
        assert_eq!(preview.domains, vec![V5Domain::Ledger]);
        let attempt = restore_bundle::commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            LATER,
            reopen,
        );
        let outcome = attempt.result.unwrap();
        assert_eq!(outcome.format_version, 4);
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books WHERE deleted = 0", [], |r| r.get(0))
            .unwrap();
        let amount: i64 = conn
            .query_row("SELECT amount_cents FROM details WHERE id = 100", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(book, 1);
        assert_eq!(amount, 321);
        assert_eq!(current_gen(&photos), outcome.photos_generation.unwrap());
        assert!(!photos.join("gen-old").exists());
    }

    #[test]
    fn ledger_domain_subset_matrix_embedded_commits() {
        let cases = [
            (
                "lsr",
                vec![V5Domain::Ledger, V5Domain::Settings, V5Domain::Rules],
            ),
            (
                "lsp",
                vec![V5Domain::Ledger, V5Domain::Settings, V5Domain::Photos],
            ),
            (
                "lrp",
                vec![V5Domain::Ledger, V5Domain::Rules, V5Domain::Photos],
            ),
        ];
        for (tag, domains) in cases {
            let mut fx = RestoreFixture::new(&format!("matrix_{tag}"), false);
            let preview = fx.preview();
            let outcome = commit_selected(
                &mut fx.slot,
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                &fx.safety,
                &preview.ticket,
                NOW,
                &domains,
                false,
                None,
            )
            .result
            .unwrap();
            let has = |d: V5Domain| domains.contains(&d);
            assert!(outcome.ledger_restored, "{tag}");
            assert_eq!(outcome.settings_restored, has(V5Domain::Settings), "{tag}");
            assert_eq!(outcome.rules_restored, has(V5Domain::Rules), "{tag}");
            assert_eq!(outcome.photos_restored, has(V5Domain::Photos), "{tag}");
            assert!(outcome.missing_photo_keys.is_empty(), "{tag}");
            assert_eq!(outcome.epoch, 1, "{tag}");
            assert_eq!(outcome.at_ms, NOW, "{tag}");
            assert_new_db(&fx.db);
            assert_configs(&fx.db, &[("current_book_id", "1")]);
            assert_configs(&fx.db, &[("alipan_token_bundle", "LOCAL-SECRET")]);
            if has(V5Domain::Settings) {
                assert_configs(&fx.db, &package_settings_state());
            } else {
                assert_configs(&fx.db, &[("app_language", "en"), ("theme_mode", "light")]);
            }
            if has(V5Domain::Rules) {
                assert_eq!(live_rules(&fx.rules), pkg_rules_map(), "{tag}");
            } else {
                assert_eq!(live_rules(&fx.rules), old_rules_map(), "{tag}");
            }
            if has(V5Domain::Photos) {
                assert_ne!(current_gen(&fx.photos), "gen-old", "{tag}");
                assert_eq!(current_gen(&fx.photos), outcome.photos_generation);
                for key in EMBEDDED_KEYS {
                    let rel = backup_package::safe_photo_key(key).unwrap();
                    assert_eq!(
                        fs::read(
                            fx.photos
                                .join(&outcome.photos_generation)
                                .join("photos")
                                .join(rel)
                        )
                        .unwrap(),
                        photo_bytes(key),
                        "{tag}:{key}"
                    );
                }
                assert!(!fx.photos.join("gen-old").exists(), "{tag}");
            } else {
                assert_eq!(current_gen(&fx.photos), "gen-old", "{tag}");
                assert_eq!(outcome.photos_generation, "gen-old", "{tag}");
                assert!(fx.photos.join("gen-old").exists(), "{tag}");
            }
            no_restore_leftovers(&fx.db, &fx.rules);
        }
    }

    #[test]
    fn real_journal_write_failure_cleans_or_blocks_and_retries() {
        // rules-only 首写 prepared 日志失败：规则未动、清理暂存/票据、无标记/journal。
        let mut fx = RestoreFixture::new("ro_journal_write_fail", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let journal_path = journal_file(&fx.db);
        let tmp_blocker = journal_path.with_extension("txt.tmp");
        fs::create_dir(&tmp_blocker).unwrap();
        let db_digest = restore_bundle::file_digest(&fx.db).unwrap();
        let attempt = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            false,
            None,
        );
        assert!(attempt.result.is_err());
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotChanged);
        assert_eq!(live_rules(&fx.rules), old_rules_map());
        assert!(!journal_path.exists());
        assert!(rollback_dirs(&fx.rules).is_empty());
        assert!(new_dirs(&fx.rules).is_empty());
        assert!(!restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_digest);
        assert_eq!(current_gen(&fx.photos), "gen-old");
        fs::remove_dir(&tmp_blocker).unwrap();

        // settings+rules：rules_done 已 fsync，前滚写 committed 日志失败 ->
        // 标记 + 保留 journal/rules 暂存/票据，修复后同票重试收敛。
        let mut fx = RestoreFixture::new("sr_resume_write_fail", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesDone),
        );
        assert!(attempt.result.is_err());
        let journal_path = journal_file(&fx.db);
        let tmp_blocker = journal_path.with_extension("txt.tmp");
        fs::create_dir(&tmp_blocker).unwrap();
        let retry = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        let err = retry.result.unwrap_err().to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert_eq!(retry.rules_outcome, RulesRestoreOutcome::RollbackIncomplete);
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert!(fs::read_to_string(&journal_path)
            .unwrap()
            .contains("phase=rules_done\n"));
        assert!(staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_ok());
        assert_configs(&fx.db, &package_settings_state());
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);
        fs::remove_dir(&tmp_blocker).unwrap();
        let retry2 = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        assert_eq!(retry2.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome = retry2.result.unwrap();
        assert!(outcome.settings_restored);
        assert!(outcome.rules_restored);
        assert_configs(&fx.db, &package_settings_state());
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(!journal_path.exists());
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        no_restore_leftovers(&fx.db, &fx.rules);
    }

    #[test]
    fn embedded_selected_photos_missing_manifest_key_rejected_even_when_missing_allowed() {
        let dir = TempDir::new("embedded_missing_ref");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (raw_pkg, _) = write_pkg(
            dir.path(),
            &source,
            "raw",
            None,
            V5PhotosMode::Embedded,
            true,
        );
        let pkg = dir.path().join("missing-ref.rstar");
        plain_embedded_package_missing_photo(&raw_pkg, &pkg, "book_2/c.webp");
        let db = dir.path().join("ledger.db");
        make_target_db(&db, 9);
        let photos = dir.path().join("photos");
        write_gen(&photos, "gen-old", &EMBEDDED_KEYS);
        let rules = dir.path().join("rules");
        write_live_rules(&rules, OLD_OVERRIDE, &old_sub_name(), OLD_SUB);
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot = Some(reopen(&db).unwrap());
        let db_before = restore_bundle::file_digest(&db).unwrap();
        let preview =
            restore_bundle::inspect_bundle(&pkg, None, &stage, slot.as_ref(), Some(&rules), NOW)
                .unwrap();
        assert_eq!(preview.photo_count, 5);
        let staging = ticket_staging(&preview.ticket);
        assert!(staging.is_dir());
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Photos],
            true,
            None,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotApplicable);
        let err = attempt_err_code(attempt, "invalid_manifest");
        assert!(err.contains("缺少账本引用"), "{err}");
        assert!(!staging.exists(), "终态完整性拒绝应清票+暂存");
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        assert_eq!(restore_bundle::file_digest(&db).unwrap(), db_before);
        assert_eq!(current_gen(&photos), "gen-old");
        assert_eq!(live_rules(&rules), old_rules_map());
        assert!(photo_sync::read_db_epoch(&db).unwrap().is_none());
        no_restore_leftovers(&db, &rules);
    }

    #[test]
    fn rules_done_unclosed_journal_blocks_changed_selection_and_converges() {
        let changed_selections: [&[V5Domain]; 5] = [
            &[V5Domain::Settings],
            &[V5Domain::Rules],
            &[V5Domain::Ledger],
            &[V5Domain::Ledger, V5Domain::Rules],
            &[V5Domain::Ledger, V5Domain::Settings, V5Domain::Rules],
        ];
        for crash in [
            V5FailPoint::AfterRulesDone,
            V5FailPoint::AfterSettingsApplied,
        ] {
            let mut fx = RestoreFixture::new(&format!("b1_changed_{crash:?}"), false);
            let preview = fx.preview();
            let staging = ticket_staging(&preview.ticket);
            let prefs_path = staging.join("prefs.json");
            let attempt = commit_selected_crash(
                &mut fx.slot,
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                &fx.safety,
                &preview.ticket,
                NOW,
                &[V5Domain::Settings, V5Domain::Rules],
                Some(crash),
            );
            assert!(attempt.result.is_err());
            assert_eq!(
                attempt.rules_outcome,
                RulesRestoreOutcome::RollbackIncomplete
            );
            let journal_path = journal_file(&fx.db);
            let mut journal_before = fs::read_to_string(&journal_path).unwrap();
            journal_before = journal_before.replace("\r\n", "\n");
            assert!(journal_before.contains("phase=rules_done\n"));
            assert!(prefs_path.is_file());
            assert!(lookup_v5_ticket(&preview.ticket).is_ok());
            let mut rollback_before = rollback_dirs(&fx.rules);
            rollback_before.sort();
            let mut new_before = new_dirs(&fx.rules);
            new_before.sort();
            assert_eq!(rollback_before.len(), 1);
            assert_eq!(new_before.len(), 1);
            let db_before = restore_bundle::file_digest(&fx.db).unwrap();
            let ledger_rollback = fx
                .db
                .parent()
                .unwrap()
                .join(format!(".ledger.db.rollback-{}", short(&preview.ticket)));
            let assert_settings_unchanged = |db: &Path| {
                if crash == V5FailPoint::AfterRulesDone {
                    assert_configs(db, &local_settings_state());
                } else {
                    assert_configs(db, &package_settings_state());
                }
            };
            assert_settings_unchanged(&fx.db);
            for selection in changed_selections {
                let attempt = commit_selected(
                    &mut fx.slot,
                    &fx.db,
                    &fx.photos,
                    Some(&fx.rules),
                    &fx.safety,
                    &preview.ticket,
                    LATER,
                    selection,
                    true,
                    None,
                );
                let outcome_tag = attempt.rules_outcome;
                let err = attempt_err_code(attempt, ERR_ROLLBACK_INCOMPLETE);
                assert!(err.contains("存在未收敛的恢复日志"), "{selection:?}: {err}");
                assert_eq!(outcome_tag, RulesRestoreOutcome::RollbackIncomplete);
                assert!(lookup_v5_ticket(&preview.ticket).is_ok());
                assert!(staging.exists());
                assert!(prefs_path.is_file());
                assert_eq!(
                    fs::read_to_string(&journal_path)
                        .unwrap()
                        .replace("\r\n", "\n"),
                    journal_before
                );
                let mut rb_now = rollback_dirs(&fx.rules);
                rb_now.sort();
                assert_eq!(rb_now, rollback_before);
                let mut new_now = new_dirs(&fx.rules);
                new_now.sort();
                assert_eq!(new_now, new_before);
                assert!(!ledger_rollback.exists());
                assert!(!restore_bundle::rollback_incomplete_marker_present(
                    &fx.rules
                ));
                assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_before);
                assert_settings_unchanged(&fx.db);
                assert_configs(&fx.db, &[("current_book_id", "9")]);
                assert_eq!(live_rules(&fx.rules), pkg_rules_map());
                assert_eq!(current_gen(&fx.photos), "gen-old");
                assert!(photo_sync::read_db_epoch(&fx.db).unwrap().is_none());
            }
            let retry = commit_selected(
                &mut fx.slot,
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                &fx.safety,
                &preview.ticket,
                LATER,
                &[V5Domain::Settings, V5Domain::Rules],
                false,
                None,
            );
            assert_eq!(retry.rules_outcome, RulesRestoreOutcome::Committed);
            let outcome = retry.result.unwrap();
            assert!(outcome.settings_restored);
            assert!(outcome.rules_restored);
            assert!(outcome.rules_safety_copy.is_none());
            assert_configs(&fx.db, &package_settings_state());
            assert_configs(&fx.db, &[("current_book_id", "9")]);
            assert_eq!(live_rules(&fx.rules), pkg_rules_map());
            assert!(!journal_path.exists());
            assert!(!staging.exists());
            assert!(lookup_v5_ticket(&preview.ticket).is_err());
            no_restore_leftovers(&fx.db, &fx.rules);
        }

        // 改选被拒后直接启动恢复也能收敛。
        let mut fx = RestoreFixture::new("b1_changed_then_recover", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesDone),
        );
        assert!(attempt.result.is_err());
        let blocked = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings],
            false,
            None,
        );
        attempt_err_code(blocked, ERR_ROLLBACK_INCOMPLETE);
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_configs(&fx.db, &package_settings_state());
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        no_restore_leftovers(&fx.db, &fx.rules);
        assert!(staging.exists());
        restore_bundle::cancel_restore(&preview.ticket).unwrap();
    }

    #[test]
    fn rules_done_unclosed_journal_blocks_other_tickets_and_new_commits() {
        let mut fx = RestoreFixture::new("b1_other_ticket", false);
        let preview = fx.preview();
        let old_staging = ticket_staging(&preview.ticket);
        let old_prefs = old_staging.join("prefs.json");
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesDone),
        );
        assert!(attempt.result.is_err());
        let journal_path = journal_file(&fx.db);
        let journal_before = fs::read_to_string(&journal_path)
            .unwrap()
            .replace("\r\n", "\n");
        let mut rollback_before = rollback_dirs(&fx.rules);
        rollback_before.sort();
        let mut new_before = new_dirs(&fx.rules);
        new_before.sort();
        let db_before = restore_bundle::file_digest(&fx.db).unwrap();

        let new_stage = fx.stage.join("second");
        let new_preview = restore_bundle::inspect_bundle(
            &fx.pkg,
            Some(PW),
            &new_stage,
            fx.slot.as_ref(),
            Some(&fx.rules),
            NOW + 1,
        )
        .unwrap();
        let new_ticket = new_preview.ticket;
        let new_staging = ticket_staging(&new_ticket);
        assert_ne!(new_ticket, preview.ticket);
        let selections: [&[V5Domain]; 3] = [
            &[V5Domain::Settings],
            &[V5Domain::Ledger],
            &[V5Domain::Ledger, V5Domain::Settings, V5Domain::Rules],
        ];
        for selection in selections {
            let attempt = commit_selected(
                &mut fx.slot,
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                &fx.safety,
                &new_ticket,
                LATER,
                selection,
                false,
                None,
            );
            let err = attempt_err_code(attempt, ERR_ROLLBACK_INCOMPLETE);
            assert!(err.contains("存在未收敛的恢复日志"), "{selection:?}: {err}");
            assert!(lookup_v5_ticket(&new_ticket).is_ok());
            assert!(new_staging.exists());
            assert!(lookup_v5_ticket(&preview.ticket).is_ok());
            assert!(old_staging.exists());
            assert!(old_prefs.is_file());
            assert_eq!(
                fs::read_to_string(&journal_path)
                    .unwrap()
                    .replace("\r\n", "\n"),
                journal_before
            );
            let mut rb_now = rollback_dirs(&fx.rules);
            rb_now.sort();
            assert_eq!(rb_now, rollback_before);
            let mut new_now = new_dirs(&fx.rules);
            new_now.sort();
            assert_eq!(new_now, new_before);
            assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_before);
            assert_configs(&fx.db, &local_settings_state());
            assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        }
        restore_bundle::cancel_restore(&new_ticket).unwrap();
        assert!(!new_staging.exists());
        assert!(old_staging.exists());
        assert!(old_prefs.is_file());
        assert_eq!(
            fs::read_to_string(&journal_path)
                .unwrap()
                .replace("\r\n", "\n"),
            journal_before
        );
        let retry = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        assert_eq!(retry.rules_outcome, RulesRestoreOutcome::Committed);
        retry.result.unwrap();
        assert_configs(&fx.db, &package_settings_state());
        assert!(!journal_path.exists());
        assert!(!old_staging.exists());
        no_restore_leftovers(&fx.db, &fx.rules);
    }

    #[test]
    fn rules_done_unclosed_journal_blocks_cancel_and_expiry_preserving_prefs() {
        let mut fx = RestoreFixture::new("b1_cancel_expire", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let prefs_path = staging.join("prefs.json");
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            Some(V5FailPoint::AfterRulesDone),
        );
        assert!(attempt.result.is_err());
        let journal_path = journal_file(&fx.db);
        let journal_before = fs::read_to_string(&journal_path)
            .unwrap()
            .replace("\r\n", "\n");
        let db_before = restore_bundle::file_digest(&fx.db).unwrap();
        let err = restore_bundle::cancel_restore(&preview.ticket)
            .unwrap_err()
            .to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert!(lookup_v5_ticket(&preview.ticket).is_ok());
        assert!(staging.exists());
        assert!(prefs_path.is_file());
        assert_eq!(
            fs::read_to_string(&journal_path)
                .unwrap()
                .replace("\r\n", "\n"),
            journal_before
        );
        assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_before);

        let expired = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            EXPIRED,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        let outcome_tag = expired.rules_outcome;
        let err = attempt_err_code(expired, ERR_ROLLBACK_INCOMPLETE);
        assert!(!err.contains(ERR_RESTORE_TICKET_EXPIRED), "{err}");
        assert_eq!(outcome_tag, RulesRestoreOutcome::RollbackIncomplete);
        assert!(lookup_v5_ticket(&preview.ticket).is_ok());
        assert!(staging.exists());
        assert!(prefs_path.is_file());
        assert_eq!(
            fs::read_to_string(&journal_path)
                .unwrap()
                .replace("\r\n", "\n"),
            journal_before
        );

        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_configs(&fx.db, &package_settings_state());
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        no_restore_leftovers(&fx.db, &fx.rules);
        assert!(!prefs_path.exists());
        assert!(staging.exists());
        restore_bundle::cancel_restore(&preview.ticket).unwrap();
        assert!(!staging.exists());
    }

    #[test]
    fn corrupt_or_unreadable_journal_blocks_commit_preserving_ticket_and_staging() {
        let mut fx = RestoreFixture::new("b1_corrupt_journal", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let prefs_path = staging.join("prefs.json");
        let journal_path = journal_file(&fx.db);
        fs::write(&journal_path, "not-a-valid-restore-journal\n").unwrap();
        let db_before = restore_bundle::file_digest(&fx.db).unwrap();
        let selections: [&[V5Domain]; 5] = [
            &[V5Domain::Settings],
            &[V5Domain::Rules],
            &[V5Domain::Ledger],
            &[V5Domain::Settings, V5Domain::Rules],
            &[V5Domain::Photos],
        ];
        for selection in selections {
            let attempt = commit_selected(
                &mut fx.slot,
                &fx.db,
                &fx.photos,
                Some(&fx.rules),
                &fx.safety,
                &preview.ticket,
                NOW,
                selection,
                false,
                None,
            );
            let outcome_tag = attempt.rules_outcome;
            let err = attempt_err_code(attempt, ERR_ROLLBACK_INCOMPLETE);
            assert!(
                err.contains("存在未收敛的恢复日志") || err.contains("存在不可解析的恢复日志"),
                "{selection:?}: {err}"
            );
            assert_eq!(outcome_tag, RulesRestoreOutcome::RollbackIncomplete);
            assert!(lookup_v5_ticket(&preview.ticket).is_ok());
            assert!(staging.exists());
            assert!(prefs_path.is_file());
            assert!(journal_path.is_file());
            assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_before);
            assert_configs(&fx.db, &local_settings_state());
            assert_eq!(live_rules(&fx.rules), old_rules_map());
        }

        // journal 路径被目录占位（读取失败）同样阻断，且不清理占位与票据暂存。
        fs::remove_file(&journal_path).unwrap();
        fs::create_dir(&journal_path).unwrap();
        let attempt = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        let outcome_tag = attempt.rules_outcome;
        let err = attempt_err_code(attempt, ERR_ROLLBACK_INCOMPLETE);
        assert!(err.contains("存在不可解析的恢复日志"), "{err}");
        assert_eq!(outcome_tag, RulesRestoreOutcome::RollbackIncomplete);
        assert!(lookup_v5_ticket(&preview.ticket).is_ok());
        assert!(staging.exists());
        assert!(prefs_path.is_file());
        assert!(journal_path.is_dir());
        assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_before);
        assert_configs(&fx.db, &local_settings_state());
        assert_eq!(live_rules(&fx.rules), old_rules_map());

        fs::remove_dir(&journal_path).unwrap();
        restore_bundle::cancel_restore(&preview.ticket).unwrap();
        assert!(!staging.exists());
    }

    #[test]
    fn prepare_rules_error_preserves_preexisting_staging_dirs() {
        let mut fx = RestoreFixture::new("b1_prepare_existing", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let op = short(&preview.ticket);
        let preexisting =
            fx.rules
                .join(format!("{}{}", restore_bundle::RESTORE_ROLLBACK_PREFIX, op));
        fs::create_dir_all(&preexisting).unwrap();
        fs::write(preexisting.join("sentinel"), b"keep").unwrap();
        let db_before = restore_bundle::file_digest(&fx.db).unwrap();
        let attempt = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Rules],
            false,
            None,
        );
        assert!(attempt.result.is_err());
        assert!(new_dirs(&fx.rules).is_empty(), "本次新建目录应清理");
        assert_eq!(fs::read(preexisting.join("sentinel")).unwrap(), b"keep");
        assert_eq!(live_rules(&fx.rules), old_rules_map());
        assert_eq!(restore_bundle::file_digest(&fx.db).unwrap(), db_before);
        assert!(!journal_file(&fx.db).exists());
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
    }

    #[test]
    fn ledger_swap_v3_committed_with_photos_recovery_cleans_old_gen_and_rollback() {
        let mut fx = RestoreFixture::new("ledger_v3_committed_photos", true);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected_crash(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Ledger, V5Domain::Rules, V5Domain::Photos],
            Some(V5FailPoint::AfterCommittedJournal),
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH_AFTER_COMMITTED"));
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::Committed);
        let op = short(&preview.ticket);
        let new_gen = format!("gen-{NOW}-{op}");
        let rollback_path = fx
            .db
            .parent()
            .unwrap()
            .join(format!(".ledger.db.rollback-{op}"));
        let journal_path = journal_file(&fx.db);
        assert_eq!(current_gen(&fx.photos), new_gen);
        assert!(fx.photos.join("gen-old").is_dir());
        assert!(rollback_path.is_file());
        assert_new_db(&fx.db);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert!(fs::read_to_string(&journal_path)
            .unwrap()
            .contains("phase=committed\n"));
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);
        let new_photos = fx.photos.join(&new_gen).join("photos");
        for key in EMBEDDED_KEYS {
            let rel = backup_package::safe_photo_key(key).unwrap();
            assert_eq!(fs::read(new_photos.join(rel)).unwrap(), photo_bytes(key));
        }
        fx.slot = None;
        let rec = restore_bundle::recover_pending_restore_status(
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            reopen,
        )
        .unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert_new_db(&fx.db);
        assert_eq!(current_gen(&fx.photos), new_gen);
        assert!(!fx.photos.join("gen-old").exists(), "旧照片代应清理");
        assert!(fx.photos.join(&new_gen).is_dir());
        assert!(!rollback_path.exists(), "旧库回滚文件应清理");
        assert!(!journal_path.exists());
        assert!(!restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        no_restore_leftovers(&fx.db, &fx.rules);
        assert!(photo_sync::read_db_epoch(&fx.db).unwrap().is_some());
        assert!(staging.exists());
        restore_bundle::cancel_restore(&preview.ticket).unwrap();
    }

    #[test]
    fn settings_rules_first_settings_tx_failure_blocks_then_same_ticket_retry_converges() {
        let mut fx = RestoreFixture::new("sr_first_tx_fail", false);
        let preview = fx.preview();
        let staging = ticket_staging(&preview.ticket);
        let prefs_path = staging.join("prefs.json");
        let journal_path = journal_file(&fx.db);
        fx.slot
            .as_ref()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER v5_abort_settings BEFORE UPDATE ON configs
                 WHEN NEW.key = 'theme_mode'
                 BEGIN SELECT RAISE(ABORT, 'injected_tx_failure'); END;",
            )
            .unwrap();
        let attempt = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        let outcome_tag = attempt.rules_outcome;
        let err = attempt.result.unwrap_err().to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert!(err.contains("injected_tx_failure"), "{err}");
        assert_eq!(outcome_tag, RulesRestoreOutcome::RollbackIncomplete);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert_configs(&fx.db, &local_settings_state());
        assert_configs(&fx.db, &[("current_book_id", "9")]);
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert!(fs::read_to_string(&journal_path)
            .unwrap()
            .contains("phase=rules_done\n"));
        assert!(staging.exists());
        assert!(prefs_path.is_file());
        assert!(lookup_v5_ticket(&preview.ticket).is_ok());
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);

        let retry_fail = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        let outcome_tag = retry_fail.rules_outcome;
        let err = retry_fail.result.unwrap_err().to_string();
        assert!(err.contains(ERR_ROLLBACK_INCOMPLETE), "{err}");
        assert!(err.contains("injected_tx_failure"), "{err}");
        assert_eq!(outcome_tag, RulesRestoreOutcome::RollbackIncomplete);
        assert!(restore_bundle::rollback_incomplete_marker_present(
            &fx.rules
        ));
        assert!(fs::read_to_string(&journal_path)
            .unwrap()
            .contains("phase=rules_done\n"));
        assert!(staging.exists());
        assert!(prefs_path.is_file());
        assert!(lookup_v5_ticket(&preview.ticket).is_ok());
        assert_configs(&fx.db, &local_settings_state());
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert_eq!(rollback_dirs(&fx.rules).len(), 1);
        assert_eq!(new_dirs(&fx.rules).len(), 1);

        fx.slot
            .as_ref()
            .unwrap()
            .execute_batch("DROP TRIGGER v5_abort_settings;")
            .unwrap();
        let retry = commit_selected(
            &mut fx.slot,
            &fx.db,
            &fx.photos,
            Some(&fx.rules),
            &fx.safety,
            &preview.ticket,
            LATER,
            &[V5Domain::Settings, V5Domain::Rules],
            false,
            None,
        );
        assert_eq!(retry.rules_outcome, RulesRestoreOutcome::Committed);
        let outcome = retry.result.unwrap();
        assert!(outcome.settings_restored);
        assert!(outcome.rules_restored);
        assert!(outcome.rules_safety_copy.is_none());
        assert_configs(&fx.db, &package_settings_state());
        assert_configs(&fx.db, &[("current_book_id", "9")]);
        assert_eq!(live_rules(&fx.rules), pkg_rules_map());
        assert!(!journal_path.exists());
        assert!(!staging.exists());
        assert!(lookup_v5_ticket(&preview.ticket).is_err());
        no_restore_leftovers(&fx.db, &fx.rules);
    }

    #[test]
    fn settings_only_without_target_db_keeps_ticket_and_does_not_cleanup() {
        let dir = TempDir::new("settings_no_target");
        let source = dir.path().join("source.db");
        make_source_db(&source, 13);
        let (pkg, _) = write_pkg(
            dir.path(),
            &source,
            "pkg",
            Some(PW),
            V5PhotosMode::Embedded,
            true,
        );
        let db = dir.path().join("ledger.db");
        let photos = dir.path().join("photos");
        let rules = dir.path().join("rules");
        fs::create_dir_all(&rules).unwrap();
        let safety = dir.path().join("safety");
        let stage = dir.path().join("stage");
        let mut slot: Option<Connection> = None;
        let preview = restore_bundle::inspect_bundle(
            &pkg,
            Some(PW),
            &stage,
            slot.as_ref(),
            Some(&rules),
            NOW,
        )
        .unwrap();
        let staging = ticket_staging(&preview.ticket);
        let attempt = commit_selected(
            &mut slot,
            &db,
            &photos,
            Some(&rules),
            &safety,
            &preview.ticket,
            NOW,
            &[V5Domain::Settings],
            false,
            None,
        );
        let outcome_tag = attempt.rules_outcome;
        let err = attempt.result.unwrap_err().to_string();
        assert!(err.contains("settings_restore_no_target"), "{err}");
        assert_eq!(outcome_tag, RulesRestoreOutcome::NotApplicable);
        assert!(lookup_v5_ticket(&preview.ticket).is_ok());
        assert!(staging.exists());
        assert!(staging.join("prefs.json").is_file());
        assert!(!db.exists());
        assert!(!journal_file(&db).exists());
    }

    fn plain_embedded_package_missing_photo(src: &Path, dest: &Path, dropped_key: &str) {
        use std::io::{BufReader, BufWriter, Read as _, Write as _};
        use zip::write::SimpleFileOptions;
        use zip::{CompressionMethod, ZipArchive, ZipWriter};
        let mut archive = ZipArchive::new(BufReader::new(File::open(src).unwrap())).unwrap();
        let mut entries: Vec<(String, Vec<u8>)> = Vec::new();
        for i in 0..archive.len() {
            let name = archive.name_for_index(i).unwrap().to_string();
            let mut entry = archive.by_index(i).unwrap();
            let mut bytes = Vec::new();
            entry.read_to_end(&mut bytes).unwrap();
            entries.push((name, bytes));
        }
        let manifest_idx = entries
            .iter()
            .position(|(name, _)| name == backup_v5::V5_MANIFEST_ENTRY)
            .unwrap();
        let manifest_text = String::from_utf8(entries.remove(manifest_idx).1).unwrap();
        let mut manifest = backup_v5::parse_v5_manifest(&manifest_text).unwrap();
        let dropped = manifest
            .photos
            .iter()
            .position(|photo| photo.key == dropped_key)
            .unwrap();
        assert_eq!(
            dropped,
            manifest.photos.len() - 1,
            "测试夹具按末尾键移除以保持编号连续"
        );
        let removed_entry = manifest.photos.remove(dropped).path;
        manifest.photo_key_set_sha256 =
            backup_v5::photo_key_set_sha256(manifest.photos.iter().map(|p| p.key.as_str()));
        entries.retain(|(name, _)| name != &removed_entry);
        entries.push((
            backup_v5::V5_MANIFEST_ENTRY.to_string(),
            backup_v5::manifest_to_text(&manifest).into_bytes(),
        ));
        let mut writer = ZipWriter::new(BufWriter::new(File::create(dest).unwrap()));
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        for (name, bytes) in &entries {
            writer.start_file(name.as_str(), opts).unwrap();
            writer.write_all(bytes).unwrap();
        }
        writer.finish().unwrap();
    }

    #[test]
    fn missing_photo_key_message_roundtrips_special_characters() {
        let keys = vec![
            "book_1/a,b;c%d.jpg".to_string(),
            "book_2/普通.webp".to_string(),
        ];
        let err = photo_missing_error(&keys).to_string();
        assert_eq!(missing_photo_keys_from_message(&err), keys);
        assert!(err.contains("missing_photo_keys=book_1/a%2Cb%3Bc%25d.jpg,book_2/普通.webp;"));
    }
}
