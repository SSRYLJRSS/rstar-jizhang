//! 数据库损坏候选与恢复阻塞人工救援实现（A17 / ADR-0087）。
//!
//! 关键安全边界：
//! - 扫描优先序固定为：`.ledger.db.restore-journal`（`rollback=`/`work=`）→ `db_dir`（隐藏 `.ledger.db.rollback-*`、
//!   `rstar-before-v12-*`、`rstar-v13-safety-*`）→ `db_dir/rstar-restore-safety/`（`rstar-before-restore-*`）
//!   → 备份根目录（`rstar-before-restore-*`）；组内按修改时间倒序，绝不跨组重排；
//! - `.restore-rollback-*` 为规则目录前缀，在全部扫描目录内一律排除；
//! - 候选快照定义为「主库 + 存在的 `-wal`」（均为普通非符号链接文件）；存在非空 `-journal` 直接拒绝；
//! - `confirm_token` 绑定主库与 `-wal`（含「无 WAL」标记）的 sha256/size/mtime_ns；
//!   `commit_db_rescue` 复制主库+`-wal` 到独占沙箱目录后再次校验副本指纹（关闭 TOCTOU），
//!   先折叠 WAL 并升级到 v13，再于 `recovery_gate` 写门内隔离原库并换入；
//! - 失败时将已隔离的原 `ledger.db`（含旁路文件）完整移回原位，还原失败则合并错误返回；
//! - `discard_db_rescue_artifacts` 在 `recovery_gate` 写门内执行，且仅允许成功恢复确认或显式放弃令牌；
//! - 所有响应与错误均脱敏（不含绝对路径、备注或金额）。

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};

use rstar_storage::backup::{self, SAFETY_PREFIX, V12_SAFETY_PREFIX, V13_SAFETY_PREFIX};
use rstar_storage::migrate::SCHEMA_VERSION;
use rstar_storage::restore_bundle;
use rstar_storage::StorageError;

use crate::api::{AppInfo, BridgeError, DbRescueCandidateDto, DbRescueInfoDto, RescueVerifyDto};

const DB_ROLLBACK_PREFIX: &str = ".ledger.db.rollback-";
const RULES_ROLLBACK_PREFIX: &str = ".restore-rollback-";
const QUARANTINE_DIR_NAME: &str = "quarantine";
const BACKUP_DIR_NAME: &str = "R星记账备份";
const LEGACY_BACKUP_SUBDIR: &str = "backups";
const MAX_REGISTRY_CANDIDATES: usize = 128;
const MAX_REGISTRY_TOKENS: usize = 128;

#[derive(Debug, Clone, PartialEq, Eq)]
struct SnapshotFingerprint {
    main_sha256: String,
    main_size: i64,
    main_mtime_ns: i128,
    wal_present: bool,
    wal_sha256: Option<String>,
    wal_size: Option<i64>,
    wal_mtime_ns: Option<i128>,
}

#[derive(Debug, Clone)]
struct CandidateEntry {
    dir_canon: PathBuf,
    allowed_roots: Vec<PathBuf>,
    path: PathBuf,
    source: String,
    size_bytes: i64,
    modified_ms: i64,
}

#[derive(Debug, Clone)]
enum TokenState {
    Verified,
    Committed {
        db_path: PathBuf,
        quarantine_path: Option<PathBuf>,
        artifacts: Vec<PathBuf>,
    },
    Abandon {
        db_path: PathBuf,
        artifacts: Vec<PathBuf>,
    },
}

#[derive(Debug, Clone)]
struct TokenEntry {
    candidate_id: String,
    dir_canon: PathBuf,
    allowed_roots: Vec<PathBuf>,
    path: PathBuf,
    fingerprint: SnapshotFingerprint,
    state: TokenState,
}

#[derive(Default)]
struct RescueRegistry {
    seq: u64,
    candidates: HashMap<String, CandidateEntry>,
    candidate_order: VecDeque<String>,
    tokens: HashMap<String, TokenEntry>,
    token_order: VecDeque<String>,
}

impl RescueRegistry {
    fn insert_candidate(&mut self, id: String, entry: CandidateEntry) {
        self.candidates.insert(id.clone(), entry);
        self.candidate_order.push_back(id);
        while self.candidates.len() > MAX_REGISTRY_CANDIDATES {
            let Some(oldest) = self.candidate_order.pop_front() else {
                break;
            };
            self.candidates.remove(&oldest);
        }
    }

    fn insert_token(&mut self, id: String, entry: TokenEntry) {
        self.tokens.insert(id.clone(), entry);
        self.token_order.push_back(id);
        while self.tokens.len() > MAX_REGISTRY_TOKENS {
            let Some(oldest) = self.token_order.pop_front() else {
                break;
            };
            self.tokens.remove(&oldest);
        }
    }

    fn clear_candidates_for_dir(&mut self, dir_canon: &Path) {
        self.candidates.retain(|_, v| v.dir_canon != dir_canon);
        self.candidate_order
            .retain(|k| self.candidates.contains_key(k));
    }

    fn invalidate_verified_tokens_for_dir(&mut self, dir_canon: &Path, keep_token: &str) {
        self.tokens.retain(|k, v| {
            !(v.dir_canon == dir_canon
                && k != keep_token
                && matches!(v.state, TokenState::Verified))
        });
        self.token_order.retain(|k| self.tokens.contains_key(k));
    }
}

static RESCUE_REGISTRY: OnceLock<Mutex<RescueRegistry>> = OnceLock::new();

fn registry() -> &'static Mutex<RescueRegistry> {
    RESCUE_REGISTRY.get_or_init(|| Mutex::new(RescueRegistry::default()))
}

fn rescue_err(code: &str, msg: &str) -> BridgeError {
    BridgeError {
        message: format!("RESCUE_ERR:{code}: {msg}"),
    }
}

fn is_safe_opaque_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 96
        && !id.contains("..")
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn next_opaque_id(reg: &mut RescueRegistry, prefix: &str) -> String {
    reg.seq = reg.seq.wrapping_add(1);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let mut hasher = Sha256::new();
    hasher.update(prefix.as_bytes());
    hasher.update(reg.seq.to_le_bytes());
    hasher.update(nanos.to_le_bytes());
    hasher.update(std::process::id().to_le_bytes());
    let digest = hasher.finalize();
    let hex = hex_encode(&digest[..12]);
    format!("{prefix}_{hex}")
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut s, "{b:02x}");
    }
    s
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn sidecar_path(path: &Path, suffix: &str) -> PathBuf {
    let mut os = path.to_path_buf().into_os_string();
    os.push(suffix);
    PathBuf::from(os)
}

/// 独占创建的临时目录守卫：无论成功、错误或早退均自动清理。
struct TempDirGuard {
    path: PathBuf,
}

impl TempDirGuard {
    fn create_exclusive(parent: &Path, prefix: &str) -> Result<Self, BridgeError> {
        let mut reg_seq = 0u64;
        for attempt in 0..32u64 {
            reg_seq = reg_seq.wrapping_add(1);
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let mut hasher = Sha256::new();
            hasher.update(prefix.as_bytes());
            hasher.update(std::process::id().to_le_bytes());
            hasher.update(nanos.to_le_bytes());
            hasher.update(attempt.to_le_bytes());
            hasher.update(reg_seq.to_le_bytes());
            let tag = hex_encode(&hasher.finalize()[..8]);
            let candidate = parent.join(format!("{prefix}_{tag}"));
            match std::fs::DirBuilder::new()
                .recursive(false)
                .create(&candidate)
            {
                Ok(()) => return Ok(Self { path: candidate }),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(_) => return Err(rescue_err("corrupt_candidate", "无法创建独占临时目录")),
            }
        }
        Err(rescue_err("corrupt_candidate", "无法创建独占临时目录"))
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

fn regular_file_meta(path: &Path) -> Option<(i64, i64, i128)> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    let size = i64::try_from(meta.len()).ok()?;
    let dur = meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()?;
    let modified_ms = i64::try_from(dur.as_millis()).ok().unwrap_or(0);
    let mtime_ns = i128::try_from(dur.as_nanos()).ok().unwrap_or(0);
    Some((size, modified_ms, mtime_ns))
}

fn file_sha256(path: &Path) -> Result<String, BridgeError> {
    let mut file = std::fs::File::open(path)
        .map_err(|_| rescue_err("corrupt_candidate", "无法读取候选文件"))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|_| rescue_err("corrupt_candidate", "读取候选文件失败"))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex_encode(&hasher.finalize()))
}

/// 采集候选快照指纹（主库 + `-wal`；拒绝符号链接与非空 `-journal`）。
fn snapshot_fingerprint(path: &Path) -> Result<SnapshotFingerprint, BridgeError> {
    let (main_size, _, main_mtime_ns) = regular_file_meta(path)
        .ok_or_else(|| rescue_err("corrupt_candidate", "候选文件缺失或为符号链接"))?;
    let main_sha256 = file_sha256(path)?;

    // 存在符号链接或非空 -journal 一律拒绝，防止热回滚日志不一致。
    let journal_path = sidecar_path(path, "-journal");
    if let Ok(meta) = std::fs::symlink_metadata(&journal_path) {
        if meta.file_type().is_symlink() {
            return Err(rescue_err(
                "corrupt_candidate",
                "候选回滚日志为符号链接，已拒绝",
            ));
        }
        if meta.is_file() && meta.len() > 0 {
            return Err(rescue_err(
                "corrupt_candidate",
                "候选库存在非空回滚日志(-journal)，暂不支持直接救援",
            ));
        }
    }

    let wal_path = sidecar_path(path, "-wal");
    let (wal_present, wal_sha256, wal_size, wal_mtime_ns) =
        match std::fs::symlink_metadata(&wal_path) {
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.is_file() {
                    return Err(rescue_err(
                        "corrupt_candidate",
                        "候选 WAL 边车为符号链接或非法文件，已拒绝",
                    ));
                }
                let size = i64::try_from(meta.len())
                    .map_err(|_| rescue_err("corrupt_candidate", "候选 WAL 文件大小异常"))?;
                let dur = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .unwrap_or_default();
                let mtime_ns = i128::try_from(dur.as_nanos()).ok().unwrap_or(0);
                let sha = file_sha256(&wal_path)?;
                (true, Some(sha), Some(size), Some(mtime_ns))
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (false, None, None, None),
            Err(_) => {
                return Err(rescue_err("corrupt_candidate", "无法检查候选 WAL 文件"));
            }
        };

    Ok(SnapshotFingerprint {
        main_sha256,
        main_size,
        main_mtime_ns,
        wal_present,
        wal_sha256,
        wal_size,
        wal_mtime_ns,
    })
}

fn canonical_dir(dir: &str) -> Result<(PathBuf, PathBuf), BridgeError> {
    let raw = PathBuf::from(dir);
    let canon = raw
        .canonicalize()
        .map_err(|_| rescue_err("corrupt_candidate", "数据库目录不可访问"))?;
    if !canon.is_dir() {
        return Err(rescue_err("corrupt_candidate", "数据库目录非法"));
    }
    Ok((raw, canon))
}

fn is_within_allowed_roots(roots: &[PathBuf], path: &Path) -> bool {
    let Ok(parent_canon) = path.parent().map(Path::canonicalize).transpose() else {
        return false;
    };
    parent_canon.is_some_and(|p| roots.iter().any(|r| p.starts_with(r)))
}

fn is_rules_rollback_name(name: &str) -> bool {
    name.starts_with(RULES_ROLLBACK_PREFIX)
}

fn is_valid_android_pkg(pkg: &str) -> bool {
    !pkg.is_empty()
        && !pkg.contains("..")
        && !pkg.starts_with('.')
        && !pkg.ends_with('.')
        && pkg
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'_')
}

/// 根据 `db_dir` 推导全部备份根目录候选（固定顺序，纯函数可测）。
///
/// 除 `db_dir/R星记账备份` 与 `db_dir/backups` 外，识别 Android 内部 files 目录布局
/// （`/data/user/<uid>/<pkg>/files` 与 `/data/data/<pkg>/files`），推导对应外置备份根。
pub(crate) fn backup_roots_for_db_dir(db_dir: &Path) -> Vec<PathBuf> {
    let mut roots = vec![
        db_dir.join(BACKUP_DIR_NAME),
        db_dir.join(LEGACY_BACKUP_SUBDIR),
    ];
    let normalized = db_dir
        .to_string_lossy()
        .replace('\\', "/")
        .trim_end_matches('/')
        .to_string();
    let derived: Option<(String, String)> =
        if let Some(rest) = normalized.strip_prefix("/data/user/") {
            let mut parts = rest.split('/');
            match (parts.next(), parts.next(), parts.next(), parts.next()) {
                (Some(uid), Some(pkg), Some("files"), None)
                    if !uid.is_empty()
                        && uid.bytes().all(|b| b.is_ascii_digit())
                        && is_valid_android_pkg(pkg) =>
                {
                    Some((uid.to_string(), pkg.to_string()))
                }
                _ => None,
            }
        } else if let Some(rest) = normalized.strip_prefix("/data/data/") {
            let mut parts = rest.split('/');
            match (parts.next(), parts.next(), parts.next()) {
                (Some(pkg), Some("files"), None) if is_valid_android_pkg(pkg) => {
                    Some(("0".to_string(), pkg.to_string()))
                }
                _ => None,
            }
        } else {
            None
        };
    if let Some((uid, pkg)) = derived {
        roots.push(PathBuf::from(format!(
            "/storage/emulated/{uid}/Android/data/{pkg}/files/{BACKUP_DIR_NAME}"
        )));
        roots.push(PathBuf::from(format!(
            "/sdcard/Android/data/{pkg}/files/{BACKUP_DIR_NAME}"
        )));
    }
    let mut deduped = Vec::new();
    for r in roots {
        if !deduped.contains(&r) {
            deduped.push(r);
        }
    }
    deduped
}

fn canonical_real_dir(path: &Path) -> Option<PathBuf> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return None;
    }
    path.canonicalize().ok()
}

fn scan_group_dir(
    scan_dir: &Path,
    dir_canon: &Path,
    allowed_roots: &[PathBuf],
    seen: &mut HashSet<PathBuf>,
    excluded_active: &HashSet<PathBuf>,
    artifacts: &mut Vec<PathBuf>,
    matcher: &dyn Fn(&str) -> Option<&'static str>,
) -> Vec<CandidateEntry> {
    let mut group = Vec::new();
    let Ok(entries) = std::fs::read_dir(scan_dir) else {
        return group;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if is_rules_rollback_name(&name) {
            continue;
        }
        let Some(source) = matcher(&name) else {
            continue;
        };
        let p = entry.path();
        if !is_within_allowed_roots(allowed_roots, &p) {
            continue;
        }
        let Some((size_bytes, modified_ms, _)) = regular_file_meta(&p) else {
            continue;
        };
        let Ok(canon) = p.canonicalize() else {
            continue;
        };
        if excluded_active.contains(&canon) || !seen.insert(canon) {
            continue;
        }
        artifacts.push(p.clone());
        group.push(CandidateEntry {
            dir_canon: dir_canon.to_path_buf(),
            allowed_roots: allowed_roots.to_vec(),
            path: p,
            source: source.to_string(),
            size_bytes,
            modified_ms,
        });
    }
    group.sort_by_key(|c| std::cmp::Reverse(c.modified_ms));
    group
}

fn collect_candidates_with_backup_roots(
    db_dir: &Path,
    dir_canon: &Path,
    backup_roots: &[PathBuf],
) -> (Vec<CandidateEntry>, bool, Vec<PathBuf>) {
    let db_path = db_dir.join("ledger.db");
    let mut allowed_roots = vec![dir_canon.to_path_buf()];
    let mut real_backup_roots = Vec::new();
    for root in backup_roots {
        if let Some(canon) = canonical_real_dir(root) {
            if !allowed_roots.contains(&canon) {
                allowed_roots.push(canon.clone());
            }
            if !real_backup_roots.contains(&canon) {
                real_backup_roots.push(canon);
            }
        }
    }

    let mut found: Vec<CandidateEntry> = Vec::new();
    let mut seen: HashSet<PathBuf> = HashSet::new();
    let mut excluded_active: HashSet<PathBuf> = HashSet::new();
    let mut artifacts: Vec<PathBuf> = Vec::new();

    let journal = backup::read_db_swap_journal(&db_path);
    let has_pending_journal = backup::has_pending_db_swap_journal(&db_path);
    let gate_active = crate::recovery_gate::is_active();

    // 1) 优先解析 .ledger.db.restore-journal 的 rollback= / work=
    if let Some(j) = journal.as_ref() {
        for (opt_name, source) in [
            (j.rollback.as_deref(), "restore_journal_rollback"),
            (j.work.as_deref(), "restore_journal_work"),
        ] {
            let Some(name) = opt_name else { continue };
            if is_rules_rollback_name(name) {
                continue;
            }
            let p = db_dir.join(name);
            if gate_active {
                if let Ok(c) = p.canonicalize() {
                    excluded_active.insert(c);
                }
                continue;
            }
            if !is_within_allowed_roots(&allowed_roots, &p) {
                continue;
            }
            let Some((size_bytes, modified_ms, _)) = regular_file_meta(&p) else {
                continue;
            };
            let Ok(canon) = p.canonicalize() else {
                continue;
            };
            if seen.insert(canon) {
                artifacts.push(p.clone());
                found.push(CandidateEntry {
                    dir_canon: dir_canon.to_path_buf(),
                    allowed_roots: allowed_roots.clone(),
                    path: p,
                    source: source.to_string(),
                    size_bytes,
                    modified_ms,
                });
            }
        }
    }

    // 2a) db_dir 组（隐藏 .ledger.db.rollback-* / rstar-before-v12-* / rstar-v13-safety-*）
    let db_dir_group = scan_group_dir(
        db_dir,
        dir_canon,
        &allowed_roots,
        &mut seen,
        &excluded_active,
        &mut artifacts,
        &|name| {
            if name.starts_with(DB_ROLLBACK_PREFIX) {
                Some("db_rollback")
            } else if name.starts_with(V12_SAFETY_PREFIX) && name.ends_with(".db") {
                Some("v12_safety")
            } else if name.starts_with(V13_SAFETY_PREFIX) && name.ends_with(".db") {
                Some("v13_safety")
            } else {
                None
            }
        },
    );
    found.extend(db_dir_group);

    // 2b) db_dir/rstar-restore-safety/ 组（rstar-before-restore-*）
    let safety_dir = db_dir.join("rstar-restore-safety");
    if canonical_real_dir(&safety_dir).is_some() {
        let safety_group = scan_group_dir(
            &safety_dir,
            dir_canon,
            &allowed_roots,
            &mut seen,
            &excluded_active,
            &mut artifacts,
            &|name| {
                if name.starts_with(SAFETY_PREFIX) && name.ends_with(".db") {
                    Some("restore_safety")
                } else {
                    None
                }
            },
        );
        found.extend(safety_group);
    }

    // 2c) 备份根目录组（按固定推导顺序逐根追加，根内 mtime 倒序）
    for backup_root in &real_backup_roots {
        let backup_group = scan_group_dir(
            backup_root,
            dir_canon,
            &allowed_roots,
            &mut seen,
            &excluded_active,
            &mut artifacts,
            &|name| {
                if name.starts_with(SAFETY_PREFIX) && name.ends_with(".db") {
                    Some("backup_safety")
                } else {
                    None
                }
            },
        );
        found.extend(backup_group);
    }

    (found, has_pending_journal, artifacts)
}

fn determine_reason(rollback_incomplete: bool, rules_rescue_blocked: bool) -> &'static str {
    if rollback_incomplete {
        "rollback_incomplete"
    } else if rules_rescue_blocked {
        "rules_rescue_blocked"
    } else {
        "corrupt_candidate"
    }
}

/// 扫描救援候选并登记不透明会话 ID（响应脱敏，无绝对路径）。
pub(crate) fn inspect_db_rescue(dir: String) -> Result<DbRescueInfoDto, BridgeError> {
    let (db_dir, dir_canon) = canonical_dir(&dir)?;
    let backup_roots = backup_roots_for_db_dir(&db_dir);
    inspect_db_rescue_inner(&db_dir, &dir_canon, &backup_roots)
}

pub(crate) fn inspect_db_rescue_inner(
    db_dir: &Path,
    dir_canon: &Path,
    backup_roots: &[PathBuf],
) -> Result<DbRescueInfoDto, BridgeError> {
    let rules_dir = db_dir.join("rules");
    let rollback_incomplete = restore_bundle::rollback_incomplete_marker_present(&rules_dir);
    let rules_rescue_blocked = crate::subscription::rescue_blocked();
    let quarantine_present = db_dir.join(QUARANTINE_DIR_NAME).is_dir();

    let (entries, has_pending_journal, artifacts) =
        collect_candidates_with_backup_roots(db_dir, dir_canon, backup_roots);
    let mut allowed_roots = vec![dir_canon.to_path_buf()];
    for e in &entries {
        for r in &e.allowed_roots {
            if !allowed_roots.contains(r) {
                allowed_roots.push(r.clone());
            }
        }
    }

    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    reg.clear_candidates_for_dir(dir_canon);
    let mut candidates = Vec::with_capacity(entries.len());
    for entry in entries {
        let id = next_opaque_id(&mut reg, "rc");
        let dto = DbRescueCandidateDto {
            candidate_id: id.clone(),
            source: entry.source.clone(),
            modified_ms: entry.modified_ms,
            size_bytes: entry.size_bytes,
        };
        reg.insert_candidate(id, entry);
        candidates.push(dto);
    }

    let abandon_token = next_opaque_id(&mut reg, "ra");
    reg.insert_token(
        abandon_token.clone(),
        TokenEntry {
            candidate_id: String::new(),
            dir_canon: dir_canon.to_path_buf(),
            allowed_roots,
            path: PathBuf::new(),
            fingerprint: SnapshotFingerprint {
                main_sha256: String::new(),
                main_size: 0,
                main_mtime_ns: 0,
                wal_present: false,
                wal_sha256: None,
                wal_size: None,
                wal_mtime_ns: None,
            },
            state: TokenState::Abandon {
                db_path: db_dir.join("ledger.db"),
                artifacts,
            },
        },
    );

    Ok(DbRescueInfoDto {
        reason: determine_reason(rollback_incomplete, rules_rescue_blocked).to_string(),
        rollback_incomplete,
        rules_rescue_blocked,
        has_pending_journal,
        quarantine_present,
        candidates,
        abandon_token,
    })
}

fn copy_snapshot_to_dir(src: &Path, dst_db: &Path, wal_present: bool) -> Result<(), BridgeError> {
    std::fs::copy(src, dst_db)
        .map_err(|_| rescue_err("corrupt_candidate", "复制候选主库副本失败"))?;
    if wal_present {
        let src_wal = sidecar_path(src, "-wal");
        let dst_wal = sidecar_path(dst_db, "-wal");
        std::fs::copy(&src_wal, &dst_wal)
            .map_err(|_| rescue_err("corrupt_candidate", "复制候选 WAL 副本失败"))?;
    }
    Ok(())
}

fn verify_sqlite_snapshot(
    path: &Path,
    wal_present: bool,
    work_db_path: &Path,
) -> Result<(bool, i32, i64, i64), BridgeError> {
    // 在独占临时副本上执行 quick_check：既不改动原候选字节/mtime/sidecar，
    // 也确保 WAL 事务完整纳入校验，同时避免 WAL 模式 VACUUM INTO 副本无法创建 -shm。
    // 临时副本落在可写应用 DB 目录（Android 不可写 env temp_dir），守卫负责失败清理。
    let tmp_guard = crate::temp_workspace::TempWorkspace::create_for_db_path(
        work_db_path,
        "rstar_rescue_verify",
    )
    .map_err(|_| rescue_err("corrupt_candidate", "无法创建候选校验临时目录"))?;
    let tmp_db = tmp_guard.path().join("candidate.db");
    copy_snapshot_to_dir(path, &tmp_db, wal_present)?;

    let conn = Connection::open_with_flags(
        &tmp_db,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|_| rescue_err("corrupt_candidate", "候选库无法打开"))?;
    let mut stmt = conn
        .prepare("PRAGMA quick_check;")
        .map_err(|_| rescue_err("corrupt_candidate", "候选库完整性校验失败"))?;
    let checks: Vec<String> = stmt
        .query_map([], |r| r.get::<_, String>(0))
        .map_err(|_| rescue_err("corrupt_candidate", "候选库完整性校验失败"))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| rescue_err("corrupt_candidate", "候选库完整性校验失败"))?;
    drop(stmt);
    let quick_check_ok = checks.len() == 1 && checks[0].eq_ignore_ascii_case("ok");
    if !quick_check_ok {
        return Err(rescue_err("corrupt_candidate", "候选库 quick_check 未通过"));
    }
    let schema_version: i32 = conn
        .query_row("PRAGMA user_version;", [], |r| r.get(0))
        .map_err(|_| rescue_err("corrupt_candidate", "无法读取候选库版本"))?;
    if !(1..=SCHEMA_VERSION).contains(&schema_version) {
        return Err(rescue_err("corrupt_candidate", "候选库版本不受支持"));
    }
    let books_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))
        .map_err(|_| rescue_err("corrupt_candidate", "候选库缺少账本表"))?;
    let details_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
        .map_err(|_| rescue_err("corrupt_candidate", "候选库缺少明细表"))?;
    drop(conn);
    drop(tmp_guard);
    Ok((quick_check_ok, schema_version, books_count, details_count))
}

/// 校验候选快照并签发绑定主库 + `-wal` 的一次性确认令牌。
pub(crate) fn verify_rescue_candidate(
    dir: String,
    candidate_id: String,
) -> Result<RescueVerifyDto, BridgeError> {
    if !is_safe_opaque_id(&candidate_id) {
        return Err(rescue_err("corrupt_candidate", "候选 ID 非法"));
    }
    let (_db_dir, dir_canon) = canonical_dir(&dir)?;
    let entry = {
        let reg = registry().lock().unwrap_or_else(|p| p.into_inner());
        reg.candidates
            .get(&candidate_id)
            .cloned()
            .ok_or_else(|| rescue_err("corrupt_candidate", "候选 ID 不存在或已过期"))?
    };
    if entry.dir_canon != dir_canon {
        return Err(rescue_err("corrupt_candidate", "候选不属于当前数据库目录"));
    }
    if !is_within_allowed_roots(&entry.allowed_roots, &entry.path) {
        return Err(rescue_err("corrupt_candidate", "候选路径越界"));
    }
    let fingerprint = snapshot_fingerprint(&entry.path)?;
    let work_db_path = dir_canon.join("ledger.db");
    let (quick_check_ok, schema_version, books_count, details_count) =
        verify_sqlite_snapshot(&entry.path, fingerprint.wal_present, &work_db_path)?;

    let modified_ms = entry.modified_ms;
    let size_bytes = fingerprint.main_size;
    let sha256_prefix = fingerprint.main_sha256.chars().take(16).collect();
    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    let confirm_token = next_opaque_id(&mut reg, "rt");
    reg.insert_token(
        confirm_token.clone(),
        TokenEntry {
            candidate_id: candidate_id.clone(),
            dir_canon,
            allowed_roots: entry.allowed_roots,
            path: entry.path,
            fingerprint,
            state: TokenState::Verified,
        },
    );

    Ok(RescueVerifyDto {
        candidate_id,
        confirm_token,
        quick_check_ok,
        schema_version,
        target_schema_version: SCHEMA_VERSION,
        needs_upgrade: schema_version < SCHEMA_VERSION,
        books_count,
        details_count,
        size_bytes,
        modified_ms,
        sha256_prefix,
    })
}

fn prepare_candidate_v13_copy(
    src: &Path,
    expected: &SnapshotFingerprint,
    sandbox_dir: &Path,
) -> Result<PathBuf, BridgeError> {
    let work_db = sandbox_dir.join("candidate.db");
    copy_snapshot_to_dir(src, &work_db, expected.wal_present)?;
    // TOCTOU 复验：直接校验已复制进沙箱的副本快照（主库 + -wal）与令牌指纹完全一致。
    let copied_fp = snapshot_fingerprint(&work_db)?;
    if copied_fp.main_sha256 != expected.main_sha256
        || copied_fp.main_size != expected.main_size
        || copied_fp.wal_present != expected.wal_present
        || copied_fp.wal_sha256 != expected.wal_sha256
        || copied_fp.wal_size != expected.wal_size
    {
        return Err(rescue_err(
            "corrupt_candidate",
            "候选快照在复制期间发生变化，请重新校验",
        ));
    }

    let res = (|| -> Result<(), StorageError> {
        let conn = Connection::open(&work_db)?;
        // 先折叠 WAL（若有），确保后续迁移与单文件换入不丢失任何已提交事务。
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        let version: i32 = conn.query_row("PRAGMA user_version;", [], |r| r.get(0))?;
        if version < 11 {
            rstar_storage::migrate::migrate_up_to(&conn, 11)?;
        }
        let version: i32 = conn.query_row("PRAGMA user_version;", [], |r| r.get(0))?;
        if version == 11 {
            conn.execute_batch("PRAGMA foreign_keys = OFF;")?;
            let inner = (|| -> Result<(), StorageError> {
                conn.execute_batch("BEGIN IMMEDIATE;")?;
                rstar_storage::migrate::migrate_v12_in_tx(&conn, None)?;
                conn.execute_batch("COMMIT;")?;
                Ok(())
            })();
            let _ = conn.execute_batch("PRAGMA foreign_keys = ON;");
            if let Err(e) = inner {
                let _ = conn.execute_batch("ROLLBACK;");
                return Err(e);
            }
        }
        let version: i32 = conn.query_row("PRAGMA user_version;", [], |r| r.get(0))?;
        if version == 12 {
            conn.execute_batch("PRAGMA foreign_keys = OFF;")?;
            let inner = (|| -> Result<(), StorageError> {
                conn.execute_batch("BEGIN IMMEDIATE;")?;
                rstar_storage::migrate::migrate_v13_in_tx(&conn)?;
                conn.execute_batch("COMMIT;")?;
                Ok(())
            })();
            let _ = conn.execute_batch("PRAGMA foreign_keys = ON;");
            if let Err(e) = inner {
                let _ = conn.execute_batch("ROLLBACK;");
                return Err(e);
            }
        }
        let final_ver: i32 = conn.query_row("PRAGMA user_version;", [], |r| r.get(0))?;
        if final_ver != SCHEMA_VERSION {
            return Err(StorageError::Invalid("候选升级后版本不符".into()));
        }
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        backup::validate_open_connection(&conn)?;
        Ok(())
    })();
    if let Err(e) = res {
        let msg = format!("候选沙箱升级校验失败: {e}");
        return Err(rescue_err("corrupt_candidate", &msg));
    }
    // 已全部 checkpoint 回主文件，清理沙箱 sidecars 保证换入单文件原子性。
    backup::remove_db_sidecars(&work_db);
    Ok(work_db)
}

fn move_with_sidecars(from: &Path, to: &Path) -> Result<Vec<(PathBuf, PathBuf)>, std::io::Error> {
    let mut moved = Vec::new();
    if from.exists() {
        std::fs::rename(from, to)?;
        moved.push((from.to_path_buf(), to.to_path_buf()));
    }
    for suffix in ["-wal", "-shm", "-journal"] {
        let fp = sidecar_path(from, suffix);
        if fp.exists() {
            let tp = sidecar_path(to, suffix);
            if let Err(e) = std::fs::rename(&fp, &tp) {
                let _ = restore_moved_pairs(&moved);
                return Err(e);
            }
            moved.push((fp, tp));
        }
    }
    Ok(moved)
}

fn restore_moved_pairs(moved: &[(PathBuf, PathBuf)]) -> Result<(), String> {
    let mut errs = Vec::new();
    for (orig, dst) in moved.iter().rev() {
        if dst.exists() {
            if let Err(e) = std::fs::rename(dst, orig) {
                log::error!(
                    "rescue rollback failed dst={} orig={} err={e}",
                    dst.display(),
                    orig.display()
                );
                errs.push(format!("{:?}", e.kind()));
            }
        }
    }
    if errs.is_empty() {
        Ok(())
    } else {
        Err(errs.join(","))
    }
}

/// 原子提交数据库救援：在 `recovery_gate` 写门内复验令牌（含 WAL）、沙箱复验并升级至 v13、
/// 隔离损坏原库、换入候选并验证；任一步失败立即将 quarantine 原文件还原回原位。
pub(crate) fn commit_db_rescue(
    dir: String,
    candidate_id: String,
    confirm_token: String,
) -> Result<AppInfo, BridgeError> {
    commit_db_rescue_inner(dir, candidate_id, confirm_token, false)
}

pub(crate) fn commit_db_rescue_inner(
    dir: String,
    candidate_id: String,
    confirm_token: String,
    #[cfg_attr(not(test), allow(unused_variables))] fail_after_quarantine: bool,
) -> Result<AppInfo, BridgeError> {
    if !is_safe_opaque_id(&candidate_id) || !is_safe_opaque_id(&confirm_token) {
        return Err(rescue_err("corrupt_candidate", "救援参数非法"));
    }
    let _write_gate = crate::recovery_gate::enter("db_rescue")?;
    let (db_dir, dir_canon) = canonical_dir(&dir)?;

    let token = {
        let reg = registry().lock().unwrap_or_else(|p| p.into_inner());
        reg.tokens
            .get(&confirm_token)
            .cloned()
            .ok_or_else(|| rescue_err("corrupt_candidate", "确认令牌不存在或已失效"))?
    };
    if !matches!(token.state, TokenState::Verified) {
        return Err(rescue_err(
            "corrupt_candidate",
            "确认令牌已被使用或不可提交",
        ));
    }
    if token.candidate_id != candidate_id || token.dir_canon != dir_canon {
        return Err(rescue_err("corrupt_candidate", "确认令牌与候选不匹配"));
    }
    if !is_within_allowed_roots(&token.allowed_roots, &token.path) {
        return Err(rescue_err("corrupt_candidate", "候选路径越界"));
    }
    let cur_fp = snapshot_fingerprint(&token.path)?;
    if cur_fp != token.fingerprint {
        return Err(rescue_err(
            "corrupt_candidate",
            "候选快照（主库或 WAL）已变更，确认令牌失效，请重新校验",
        ));
    }

    let db_path = db_dir.join("ledger.db");
    let seq = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    // 沙箱目录位于 db_dir 下（同文件系统保证 rename 原子），Drop 自动清理。
    let sandbox_guard = TempDirGuard::create_exclusive(&db_dir, ".ledger.db.rescue-work")?;
    let work_path =
        prepare_candidate_v13_copy(&token.path, &token.fingerprint, &sandbox_guard.path)?;

    let quarantine_dir = db_dir.join(QUARANTINE_DIR_NAME);
    if std::fs::create_dir_all(&quarantine_dir).is_err() {
        return Err(rescue_err("corrupt_candidate", "无法创建隔离目录"));
    }
    let quarantine_path = quarantine_dir.join(format!("corrupt-{}-{seq}.db", now_ms()));

    crate::api::close_global_conn_for_rescue();
    let moved = match move_with_sidecars(&db_path, &quarantine_path) {
        Ok(m) => m,
        Err(_) => {
            return Err(rescue_err("corrupt_candidate", "无法隔离原数据库文件"));
        }
    };

    let swap_res: Result<AppInfo, BridgeError> = (|| {
        #[cfg(test)]
        if fail_after_quarantine {
            return Err(rescue_err("corrupt_candidate", "模拟提交中途失败"));
        }
        std::fs::rename(&work_path, &db_path)
            .map_err(|_| rescue_err("corrupt_candidate", "候选换入主库失败"))?;
        let conn = rstar_storage::open(&db_path)
            .map_err(|e| rescue_err("corrupt_candidate", &format!("换入后打开失败: {e}")))?;
        backup::validate_open_connection(&conn)
            .map_err(|e| rescue_err("corrupt_candidate", &format!("换入后校验失败: {e}")))?;
        crate::api::install_rescued_connection(db_path.clone(), conn)
    })();

    let info = match swap_res {
        Ok(info) => info,
        Err(e) => {
            crate::api::close_global_conn_for_rescue();
            backup::remove_file_with_sidecars(&db_path);
            if let Err(rb_err) = restore_moved_pairs(&moved) {
                return Err(rescue_err(
                    "corrupt_candidate",
                    &format!(
                        "{}；原现场还原失败（{rb_err}），隔离文件仍保留在 quarantine 目录",
                        e.message
                    ),
                ));
            }
            return Err(e);
        }
    };

    let mut artifacts = Vec::new();
    if let Some(j) = backup::read_db_swap_journal(&db_path) {
        if let Some(rb) = j.rollback {
            artifacts.push(db_dir.join(rb));
        }
        if let Some(wk) = j.work {
            artifacts.push(db_dir.join(wk));
        }
    }
    artifacts.push(token.path.clone());
    backup::clear_db_swap_journal(&db_path);

    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    reg.invalidate_verified_tokens_for_dir(&dir_canon, &confirm_token);
    if let Some(entry) = reg.tokens.get_mut(&confirm_token) {
        entry.state = TokenState::Committed {
            db_path,
            quarantine_path: (!moved.is_empty()).then_some(quarantine_path),
            artifacts,
        };
    }
    Ok(info)
}

/// 清理救援现场：在 `recovery_gate` 写门内执行，仅允许成功恢复确认或显式放弃令牌。
pub(crate) fn discard_db_rescue_artifacts(
    dir: String,
    confirm_token: String,
) -> Result<(), BridgeError> {
    if !is_safe_opaque_id(&confirm_token) {
        return Err(rescue_err("corrupt_candidate", "清理确认令牌非法"));
    }
    let _write_gate = crate::recovery_gate::enter("db_rescue_discard")?;
    let (_db_dir, dir_canon) = canonical_dir(&dir)?;
    let entry = {
        let reg = registry().lock().unwrap_or_else(|p| p.into_inner());
        reg.tokens
            .get(&confirm_token)
            .cloned()
            .ok_or_else(|| rescue_err("corrupt_candidate", "清理确认令牌不存在或已失效"))?
    };
    if entry.dir_canon != dir_canon {
        return Err(rescue_err("corrupt_candidate", "清理确认令牌与目录不匹配"));
    }
    let (db_path, quarantine_path, artifacts) = match entry.state {
        TokenState::Verified => {
            return Err(rescue_err(
                "corrupt_candidate",
                "未完成恢复确认，拒绝清理救援现场",
            ));
        }
        TokenState::Committed {
            db_path,
            quarantine_path,
            artifacts,
        } => (db_path, quarantine_path, artifacts),
        TokenState::Abandon { db_path, artifacts } => (db_path, None, artifacts),
    };
    let db_canon = db_path.canonicalize().ok();
    if let Some(q) = quarantine_path {
        if is_within_allowed_roots(&entry.allowed_roots, &q) {
            backup::remove_file_with_sidecars(&q);
        }
    }
    for a in artifacts {
        if db_canon.is_some() && a.canonicalize().ok() == db_canon {
            continue;
        }
        if a.file_name()
            .and_then(|n| n.to_str())
            .is_some_and(is_rules_rollback_name)
        {
            continue;
        }
        if is_within_allowed_roots(&entry.allowed_roots, &a) {
            backup::remove_file_with_sidecars(&a);
        }
    }
    backup::clear_db_swap_journal(&db_path);
    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    reg.tokens.remove(&confirm_token);
    Ok(())
}

#[cfg(test)]
pub(crate) fn test_restore_moved_pairs(moved: &[(PathBuf, PathBuf)]) -> Result<(), String> {
    restore_moved_pairs(moved)
}
