//! 数据库损坏候选与恢复阻塞人工救援实现（A17 / ADR-0087）。
//!
//! 关键安全边界：
//! - 扫描优先读 `.ledger.db.restore-journal` 的 `rollback=` / `work=`，再回退扫描三处真实目录；
//! - 隐藏文件 `.ledger.db.rollback-*`（带前导点）入 DB 候选；`.restore-rollback-*` 为规则目录前缀，绝不入候选；
//! - 拒绝符号链接、路径分隔符、`..` 与越界 canonical 路径；
//! - `candidate_id` 与 `confirm_token` 均由进程内注册表签发为不透明 ID，响应与错误均脱敏（不含绝对路径/备注/金额）；
//! - `commit_db_rescue` 失败时将已隔离的原 `ledger.db`（含 `-wal`/`-shm`/`-journal`）原子移回原位，零现场破坏；
//! - `discard_db_rescue_artifacts` 仅在成功恢复后确认或经显式放弃令牌二次确认时允许清理。

use std::collections::{HashMap, HashSet};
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
const BACKUP_SUBDIRS: &[&str] = &["R星记账备份", "backups"];

#[derive(Debug, Clone)]
struct CandidateEntry {
    dir_canon: PathBuf,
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
    path: PathBuf,
    sha256: String,
    size_bytes: i64,
    modified_ms: i64,
    state: TokenState,
}

#[derive(Default)]
struct RescueRegistry {
    seq: u64,
    candidates: HashMap<String, CandidateEntry>,
    tokens: HashMap<String, TokenEntry>,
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

fn regular_file_meta(path: &Path) -> Option<(i64, i64)> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    let size = i64::try_from(meta.len()).ok()?;
    let modified_ms = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    Some((size, modified_ms))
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

fn is_within_dir(dir_canon: &Path, path: &Path) -> bool {
    let Ok(parent_canon) = path.parent().map(Path::canonicalize).transpose() else {
        return false;
    };
    parent_canon.is_some_and(|p| p.starts_with(dir_canon))
}

fn is_rules_rollback_name(name: &str) -> bool {
    name.starts_with(RULES_ROLLBACK_PREFIX)
}

fn collect_candidates(
    db_dir: &Path,
    dir_canon: &Path,
) -> (Vec<CandidateEntry>, bool, Vec<PathBuf>) {
    let db_path = db_dir.join("ledger.db");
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
            if !is_within_dir(dir_canon, &p) {
                continue;
            }
            let Some((size_bytes, modified_ms)) = regular_file_meta(&p) else {
                continue;
            };
            let Ok(canon) = p.canonicalize() else {
                continue;
            };
            if seen.insert(canon.clone()) {
                artifacts.push(p.clone());
                found.push(CandidateEntry {
                    dir_canon: dir_canon.to_path_buf(),
                    path: p,
                    source: source.to_string(),
                    size_bytes,
                    modified_ms,
                });
            }
        }
    }

    // 2) 回退扫描三处真实目录（跳过符号链接与 .restore-rollback-* 规则目录前缀）
    let mut fallback: Vec<CandidateEntry> = Vec::new();
    let mut push_from_dir = |scan_dir: &Path, matcher: &dyn Fn(&str) -> Option<&'static str>| {
        let Ok(entries) = std::fs::read_dir(scan_dir) else {
            return;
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
            if !is_within_dir(dir_canon, &p) {
                continue;
            }
            let Some((size_bytes, modified_ms)) = regular_file_meta(&p) else {
                continue;
            };
            let Ok(canon) = p.canonicalize() else {
                continue;
            };
            if excluded_active.contains(&canon) || !seen.insert(canon) {
                continue;
            }
            artifacts.push(p.clone());
            fallback.push(CandidateEntry {
                dir_canon: dir_canon.to_path_buf(),
                path: p,
                source: source.to_string(),
                size_bytes,
                modified_ms,
            });
        }
    };

    // 2a) db_dir: 隐藏 .ledger.db.rollback-* / rstar-before-v12-* / rstar-v13-safety-*
    push_from_dir(db_dir, &|name| {
        if name.starts_with(DB_ROLLBACK_PREFIX) {
            Some("db_rollback")
        } else if name.starts_with(V12_SAFETY_PREFIX) && name.ends_with(".db") {
            Some("v12_safety")
        } else if name.starts_with(V13_SAFETY_PREFIX) && name.ends_with(".db") {
            Some("v13_safety")
        } else {
            None
        }
    });

    // 2b) db_dir/rstar-restore-safety/: rstar-before-restore-*
    let safety_dir = db_dir.join("rstar-restore-safety");
    if safety_dir.is_dir() {
        push_from_dir(&safety_dir, &|name| {
            if name.starts_with(SAFETY_PREFIX) && name.ends_with(".db") {
                Some("restore_safety")
            } else {
                None
            }
        });
    }

    // 2c) 备份根目录：rstar-before-restore-*
    for sub in BACKUP_SUBDIRS {
        let backup_dir = db_dir.join(sub);
        if backup_dir.is_dir() {
            push_from_dir(&backup_dir, &|name| {
                if name.starts_with(SAFETY_PREFIX) && name.ends_with(".db") {
                    Some("backup_safety")
                } else {
                    None
                }
            });
        }
    }

    fallback.sort_by_key(|c| std::cmp::Reverse(c.modified_ms));
    found.extend(fallback);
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
    let rules_dir = db_dir.join("rules");
    let rollback_incomplete = restore_bundle::rollback_incomplete_marker_present(&rules_dir);
    let rules_rescue_blocked = crate::subscription::rescue_blocked();
    let quarantine_present = db_dir.join(QUARANTINE_DIR_NAME).is_dir();

    let (entries, has_pending_journal, artifacts) = collect_candidates(&db_dir, &dir_canon);
    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    let mut candidates = Vec::with_capacity(entries.len());
    for entry in entries {
        let id = next_opaque_id(&mut reg, "rc");
        let dto = DbRescueCandidateDto {
            candidate_id: id.clone(),
            source: entry.source.clone(),
            modified_ms: entry.modified_ms,
            size_bytes: entry.size_bytes,
        };
        reg.candidates.insert(id, entry);
        candidates.push(dto);
    }

    let abandon_token = next_opaque_id(&mut reg, "ra");
    reg.tokens.insert(
        abandon_token.clone(),
        TokenEntry {
            candidate_id: String::new(),
            dir_canon,
            path: PathBuf::new(),
            sha256: String::new(),
            size_bytes: 0,
            modified_ms: 0,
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

fn verify_sqlite_readonly(path: &Path) -> Result<(bool, i32, i64, i64), BridgeError> {
    // 在独立临时副本上执行 quick_check：既绝不改动原候选字节/mtime/sidecar，
    // 也避免 WAL 模式的 VACUUM INTO 副本在只读句柄下因无法创建 -shm 而误报失败。
    let seq = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_dir =
        std::env::temp_dir().join(format!("rstar_rescue_verify_{}_{seq}", std::process::id()));
    let _ = std::fs::create_dir_all(&tmp_dir);
    let tmp_db = tmp_dir.join("candidate.db");
    let copy_res = (|| -> Result<(), std::io::Error> {
        std::fs::copy(path, &tmp_db)?;
        let suffix = "-wal";
        let mut src_s = path.to_path_buf().into_os_string();
        src_s.push(suffix);
        let src_side = PathBuf::from(src_s);
        if src_side.is_file() {
            let dst_side = tmp_dir.join(format!("candidate.db{suffix}"));
            std::fs::copy(&src_side, &dst_side)?;
        }
        Ok(())
    })();
    if copy_res.is_err() {
        let _ = std::fs::remove_dir_all(&tmp_dir);
        return Err(rescue_err("corrupt_candidate", "无法创建候选校验副本"));
    }
    let res = (|| -> Result<(bool, i32, i64, i64), BridgeError> {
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
        Ok((quick_check_ok, schema_version, books_count, details_count))
    })();
    let _ = std::fs::remove_dir_all(&tmp_dir);
    res
}

/// 只读校验候选并签发绑定 `(candidate_id, sha256, size, mtime, target_v13_shape)` 的确认令牌。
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
    if !is_within_dir(&dir_canon, &entry.path) {
        return Err(rescue_err("corrupt_candidate", "候选路径越界"));
    }
    let (size_bytes, modified_ms) = regular_file_meta(&entry.path)
        .ok_or_else(|| rescue_err("corrupt_candidate", "候选文件缺失或为符号链接"))?;
    let sha256 = file_sha256(&entry.path)?;
    let (quick_check_ok, schema_version, books_count, details_count) =
        verify_sqlite_readonly(&entry.path)?;

    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    let confirm_token = next_opaque_id(&mut reg, "rt");
    reg.tokens.insert(
        confirm_token.clone(),
        TokenEntry {
            candidate_id: candidate_id.clone(),
            dir_canon,
            path: entry.path,
            sha256: sha256.clone(),
            size_bytes,
            modified_ms,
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
        sha256_prefix: sha256.chars().take(16).collect(),
    })
}

fn prepare_candidate_v13_copy(src: &Path, work: &Path) -> Result<(), BridgeError> {
    std::fs::copy(src, work).map_err(|_| rescue_err("corrupt_candidate", "复制候选副本失败"))?;
    let res = (|| -> Result<(), StorageError> {
        let conn = Connection::open(work)?;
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
        backup::validate_open_connection(&conn)?;
        Ok(())
    })();
    if let Err(e) = res {
        backup::remove_file_with_sidecars(work);
        let msg = format!("候选沙箱升级校验失败: {e}");
        return Err(rescue_err("corrupt_candidate", &msg));
    }
    Ok(())
}

fn move_with_sidecars(from: &Path, to: &Path) -> Result<Vec<(PathBuf, PathBuf)>, std::io::Error> {
    let mut moved = Vec::new();
    if from.exists() {
        std::fs::rename(from, to)?;
        moved.push((from.to_path_buf(), to.to_path_buf()));
    }
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut f = from.to_path_buf().into_os_string();
        f.push(suffix);
        let fp = PathBuf::from(f);
        if fp.exists() {
            let mut t = to.to_path_buf().into_os_string();
            t.push(suffix);
            let tp = PathBuf::from(t);
            if let Err(e) = std::fs::rename(&fp, &tp) {
                for (orig, dst) in moved.into_iter().rev() {
                    let _ = std::fs::rename(dst, orig);
                }
                return Err(e);
            }
            moved.push((fp, tp));
        }
    }
    Ok(moved)
}

fn restore_moved_pairs(moved: Vec<(PathBuf, PathBuf)>) {
    for (orig, dst) in moved.into_iter().rev() {
        if dst.exists() {
            let _ = std::fs::rename(&dst, &orig);
        }
    }
}

/// 原子提交数据库救援：在 `recovery_gate` 写门内复验令牌、隔离损坏原库、换入候选并验证；
/// 任一步失败立即将 quarantine 原文件还原回 `ledger.db` 原位。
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
    if !is_within_dir(&dir_canon, &token.path) {
        return Err(rescue_err("corrupt_candidate", "候选路径越界"));
    }
    let (cur_size, cur_mtime) = regular_file_meta(&token.path)
        .ok_or_else(|| rescue_err("corrupt_candidate", "候选文件缺失或为符号链接"))?;
    let cur_sha = file_sha256(&token.path)?;
    if cur_size != token.size_bytes || cur_mtime != token.modified_ms || cur_sha != token.sha256 {
        return Err(rescue_err(
            "corrupt_candidate",
            "候选文件已变更，确认令牌失效，请重新校验",
        ));
    }

    let db_path = db_dir.join("ledger.db");
    let seq = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let work_path = db_dir.join(format!(
        ".ledger.db.rescue-work-{}-{seq}",
        std::process::id()
    ));
    // 先在沙箱副本上完成必要的 v13 迁移与完整校验，失败前绝不触碰原 ledger.db。
    prepare_candidate_v13_copy(&token.path, &work_path)?;

    let quarantine_dir = db_dir.join(QUARANTINE_DIR_NAME);
    if std::fs::create_dir_all(&quarantine_dir).is_err() {
        backup::remove_file_with_sidecars(&work_path);
        return Err(rescue_err("corrupt_candidate", "无法创建隔离目录"));
    }
    let quarantine_path = quarantine_dir.join(format!("corrupt-{}-{seq}.db", now_ms()));

    // 释放全局连接后将损坏原库（含旁路文件）移入 quarantine。
    crate::api::close_global_conn_for_rescue();
    let moved = match move_with_sidecars(&db_path, &quarantine_path) {
        Ok(m) => m,
        Err(_) => {
            backup::remove_file_with_sidecars(&work_path);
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
            // 失败零破坏：清理失败候选并把已隔离的损坏原现场完整还原回原位。
            crate::api::close_global_conn_for_rescue();
            backup::remove_file_with_sidecars(&db_path);
            backup::remove_file_with_sidecars(&work_path);
            restore_moved_pairs(moved);
            return Err(e);
        }
    };

    // 记录本次提交后允许显式清理的现场集合（保留现场直到用户确认 discard）。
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
    // 清除换库日志，防止下次启动再次命中旧 corrupt_candidate 阻断。
    backup::clear_db_swap_journal(&db_path);

    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    if let Some(entry) = reg.tokens.get_mut(&confirm_token) {
        entry.state = TokenState::Committed {
            db_path,
            quarantine_path: (!moved.is_empty()).then_some(quarantine_path),
            artifacts,
        };
    }
    Ok(info)
}

/// 清理救援现场：仅允许在成功恢复后确认，或经显式放弃令牌二次确认时执行。
pub(crate) fn discard_db_rescue_artifacts(
    dir: String,
    confirm_token: String,
) -> Result<(), BridgeError> {
    if !is_safe_opaque_id(&confirm_token) {
        return Err(rescue_err("corrupt_candidate", "清理确认令牌非法"));
    }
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
    match entry.state {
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
        } => {
            let db_canon = db_path.canonicalize().ok();
            if let Some(q) = quarantine_path {
                if is_within_dir(&dir_canon, &q) {
                    backup::remove_file_with_sidecars(&q);
                }
            }
            for a in artifacts {
                // 绝不删主库或规则回滚目录。
                if db_canon.is_some() && a.canonicalize().ok() == db_canon {
                    continue;
                }
                if a.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(is_rules_rollback_name)
                {
                    continue;
                }
                if is_within_dir(&dir_canon, &a) {
                    backup::remove_file_with_sidecars(&a);
                }
            }
            backup::clear_db_swap_journal(&db_path);
        }
        TokenState::Abandon { db_path, artifacts } => {
            let db_canon = db_path.canonicalize().ok();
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
                if is_within_dir(&dir_canon, &a) {
                    backup::remove_file_with_sidecars(&a);
                }
            }
            backup::clear_db_swap_journal(&db_path);
        }
    }
    let mut reg = registry().lock().unwrap_or_else(|p| p.into_inner());
    reg.tokens.remove(&confirm_token);
    Ok(())
}
