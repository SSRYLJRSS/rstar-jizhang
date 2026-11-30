//! 本地备份 / 恢复（WP-23b，ADR-0019 D1/D2）。
//!
//! - 备份 = `VACUUM INTO` 生成的一致性快照（单文件 `.db`）+ 同名 `.json` 清单；
//! - 目录由调用方给出（Android 为应用外置 files 目录，Dart 经 path_provider 取）；
//! - 恢复前由 bridge 先生成 `rstar-before-restore-*.db` 安全副本，再覆盖主库；
//! - 路径只允许落在备份目录内（规范化后 `starts_with` 校验，防目录穿越）。

use std::path::{Path, PathBuf};

use rusqlite::{Connection, OpenFlags};

use crate::migrate::{current_version, SCHEMA_VERSION};
use crate::timeutil::{civil_from_days, DAY_MS};
use crate::StorageError;

/// 备份文件前缀（新备份使用；列表同时识别旧前缀）。
pub const BACKUP_PREFIX: &str = "rstar-";
/// 旧品牌前缀：改名前的备份仍可列出/恢复（只读兼容）。
pub const LEGACY_BACKUP_PREFIX: &str = "xxjz-";
/// 恢复前安全副本前缀。
pub const SAFETY_PREFIX: &str = "rstar-before-restore-";
/// 旧品牌安全副本前缀（不进列表）。
pub const LEGACY_SAFETY_PREFIX: &str = "xxjz-before-restore-";
/// 毫秒/小时/分钟。
const HOUR_MS: i64 = 3_600_000;
const MIN_MS: i64 = 60_000;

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

/// 生成一次备份（`dir/rstar-<时间戳>.db` + `.json`），返回元信息。
pub fn create_snapshot(
    conn: &Connection,
    dir: &Path,
    now_ms: i64,
    app_version: &str,
) -> Result<BackupInfo, StorageError> {
    std::fs::create_dir_all(dir)?;
    let base = format!("{BACKUP_PREFIX}{}", stamp(now_ms));
    let mut name = format!("{base}.db");
    let mut n = 1;
    while dir.join(&name).exists() {
        name = format!("{base}-{n}.db");
        n += 1;
    }
    let dest = dir.join(&name);
    vacuum_into(conn, &dest)?;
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

/// 恢复前安全副本（`rstar-before-restore-<时间戳>.db`；不进备份列表）。
pub fn create_safety_copy(
    conn: &Connection,
    dir: &Path,
    now_ms: i64,
) -> Result<PathBuf, StorageError> {
    std::fs::create_dir_all(dir)?;
    let mut dest = dir.join(format!("{SAFETY_PREFIX}{}.db", stamp(now_ms)));
    let mut n = 1;
    while dest.exists() {
        dest = dir.join(format!("{SAFETY_PREFIX}{}-{n}.db", stamp(now_ms)));
        n += 1;
    }
    vacuum_into(conn, &dest)?;
    Ok(dest)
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
        // 只列正式备份（新/旧品牌前缀都识别）；安全副本不进列表
        let is_backup = name.starts_with(BACKUP_PREFIX) || name.starts_with(LEGACY_BACKUP_PREFIX);
        if !is_backup
            || !name.ends_with(".db")
            || name.starts_with(SAFETY_PREFIX)
            || name.starts_with(LEGACY_SAFETY_PREFIX)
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
            }),
        }
    }
    out.sort_by(|a, b| b.created_ms.cmp(&a.created_ms).then(b.name.cmp(&a.name)));
    Ok(out)
}

/// 校验备份文件（只读打开；结构 + 版本）。
pub fn validate_snapshot(path: &Path) -> Result<BackupInfo, StorageError> {
    if !path.is_file() {
        return Err(StorageError::Invalid("备份文件不存在".into()));
    }
    let info = read_meta(path, 0)?;
    if !info.valid {
        return Err(StorageError::Invalid(
            "备份文件不可用（版本过新或结构缺失）".into(),
        ));
    }
    Ok(info)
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
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::repo::{AccountRepo, Detail, DetailRepo};
    use crate::{seed, testutil::seeded_conn};

    fn temp_dir(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("rstar_backup_{}_{}", tag, std::process::id()));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        p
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
    fn list_snapshots_accepts_legacy_prefix() {
        // 改名兼容：旧品牌 `xxjz-*.db` 仍能列出；旧安全副本 `xxjz-before-restore-*` 不列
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
        assert!(names.contains(&"xxjz-20250101-000000.db"), "旧前缀应可列出");
        assert!(
            !names.iter().any(|n| n.starts_with("xxjz-before-restore-")),
            "旧安全副本不应进列表"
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
}
