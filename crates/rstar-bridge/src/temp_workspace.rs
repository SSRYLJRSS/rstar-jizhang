//! 数据库同目录临时工作区（bridge 内部实现，不导出 FRB/JNI）。
//!
//! Android 应用进程的 `std::env::temp_dir()` 指向不可写的 `/data/local/tmp`（或
//! 不存在的 `/tmp`），迁移预览、救援校验等需要临时快照的路径不能依赖它。这里把
//! 临时工作区放在数据库文件所在目录下：优先使用同目录专用隐藏子目录
//! `.rstar-tmp`（700 权限）；若专用子目录无法创建或占用，则回退到数据库父目录
//! 本身直接建唯一工作目录。工作区只通过 [`TempWorkspace`] 的 RAII 守卫持有，
//! 任何提前返回或中途失败都会 `remove_dir_all` 清理，不留下半成品。

use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

const DEDICATED_TMP_DIR: &str = ".rstar-tmp";
const MAX_CREATE_ATTEMPTS: u64 = 32;

static WORKSPACE_SEQ: AtomicU64 = AtomicU64::new(1);

/// 一次临时工作区的 RAII 守卫；Drop 时递归删除工作目录并在空时移除专用子目录。
pub(crate) struct TempWorkspace {
    path: PathBuf,
    cleanup_root: Option<PathBuf>,
}

impl TempWorkspace {
    /// 在 `db_path` 的父目录下创建临时工作目录。
    ///
    /// 优先 `db_path.parent()/.rstar-tmp/<prefix>_<uid>_<seq>`；若专用子目录创建失败
    /// 或无法在其中独占创建工作目录，则回退为 `db_path.parent()/<prefix>_<uid>_<seq>`。
    /// 失败时不遗留半创建目录。
    pub(crate) fn create_for_db_path(db_path: &Path, prefix: &str) -> io::Result<Self> {
        let parent = db_path
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty());
        let Some(parent) = parent else {
            return Self::create_unique_in(Path::new("."), prefix, None);
        };

        let dedicated = parent.join(DEDICATED_TMP_DIR);
        let mut dedicated_error: Option<io::Error> = None;
        for _ in 0..2 {
            if let Err(err) = ensure_private_dir(&dedicated) {
                dedicated_error = Some(err);
                break;
            }
            match Self::create_unique_in(&dedicated, prefix, Some(dedicated.clone())) {
                Ok(workspace) => return Ok(workspace),
                Err(err) if err.kind() == io::ErrorKind::NotFound => {
                    // 并发调用可能刚删掉空专用目录，重新确保目录存在后再试一次。
                    continue;
                }
                Err(err) => {
                    let _ = std::fs::remove_dir(&dedicated);
                    dedicated_error = Some(err);
                    break;
                }
            }
        }

        match Self::create_unique_in(parent, prefix, None) {
            Ok(workspace) => Ok(workspace),
            Err(fallback_err) => Err(dedicated_error.unwrap_or(fallback_err)),
        }
    }

    /// 当前工作目录（调用方应使用其父目录承载快照/沙箱子路径）。
    pub(crate) fn path(&self) -> &Path {
        &self.path
    }

    fn create_unique_in(
        root: &Path,
        prefix: &str,
        cleanup_root: Option<PathBuf>,
    ) -> io::Result<Self> {
        let mut last_exists: Option<io::Error> = None;
        for _ in 0..MAX_CREATE_ATTEMPTS {
            let seq = WORKSPACE_SEQ.fetch_add(1, Ordering::Relaxed);
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|duration| duration.as_nanos())
                .unwrap_or(0);
            let candidate = root.join(format!("{prefix}_{}_{}_{seq}", std::process::id(), nanos));
            match std::fs::DirBuilder::new()
                .recursive(false)
                .create(&candidate)
            {
                Ok(()) => {
                    return Ok(Self {
                        path: candidate,
                        cleanup_root,
                    });
                }
                Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {
                    last_exists = Some(err);
                }
                Err(err) => return Err(err),
            }
        }
        Err(last_exists.unwrap_or_else(|| {
            io::Error::new(
                io::ErrorKind::AlreadyExists,
                "无法创建唯一临时工作目录（重试耗尽）",
            )
        }))
    }
}

impl Drop for TempWorkspace {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
        if let Some(root) = &self.cleanup_root {
            let _ = std::fs::remove_dir(root);
        }
    }
}

fn ensure_private_dir(path: &Path) -> io::Result<()> {
    std::fs::create_dir_all(path)?;
    let meta = std::fs::symlink_metadata(path)?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "临时工作区根路径不是目录",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;

    fn test_base(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "rstar-temp-workspace-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn workspace_prefers_dedicated_dir_and_cleans_partial_files() {
        let base = test_base("dedicated");
        let db_path = base.join("ledger.db");
        std::fs::write(&db_path, b"synthetic").unwrap();

        let workspace_path = {
            let workspace = TempWorkspace::create_for_db_path(&db_path, "unit").unwrap();
            let path = workspace.path().to_path_buf();
            assert_eq!(path.parent().unwrap(), base.join(DEDICATED_TMP_DIR));
            assert!(path.is_dir());
            std::fs::write(path.join("half-written.tmp"), b"partial").unwrap();
            path
        };

        assert!(!workspace_path.exists());
        assert!(!base.join(DEDICATED_TMP_DIR).exists());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn workspace_falls_back_to_db_parent_when_dedicated_dir_unavailable() {
        let base = test_base("fallback");
        let db_path = base.join("ledger.db");
        std::fs::write(&db_path, b"synthetic").unwrap();
        let blocker = base.join(DEDICATED_TMP_DIR);
        std::fs::write(&blocker, b"not a directory").unwrap();

        let workspace_path = {
            let workspace = TempWorkspace::create_for_db_path(&db_path, "fallback").unwrap();
            let path = workspace.path().to_path_buf();
            assert_eq!(path.parent().unwrap(), base.as_path());
            assert!(path
                .file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("fallback_"));
            std::fs::write(path.join("half-written.tmp"), b"partial").unwrap();
            path
        };

        assert!(!workspace_path.exists());
        assert!(blocker.is_file());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn live_migration_preview_uses_db_dir_under_broken_env_temp() {
        if std::env::var_os("RSTAR_ITEM89_7B_CHILD").is_none() {
            let base = test_base("broken-env-temp");
            let writable = base.join("writable");
            std::fs::create_dir_all(&writable).unwrap();
            let blocker = base.join("not-a-directory");
            std::fs::write(&blocker, b"blocker").unwrap();
            // 指向常规文件下的子路径：任何对该路径的建目录/写文件都会失败。
            let poisoned_temp = blocker.join("temp");
            let exe = std::env::current_exe().unwrap();
            let output = std::process::Command::new(exe)
                .arg("live_migration_preview_uses_db_dir_under_broken_env_temp")
                .arg("--nocapture")
                .env("RSTAR_ITEM89_7B_CHILD", "1")
                .env("RSTAR_ITEM89_7B_DB_DIR", &writable)
                .env("TMPDIR", &poisoned_temp)
                .env("TEMP", &poisoned_temp)
                .env("TMP", &poisoned_temp)
                .output()
                .unwrap();
            let _ = std::fs::remove_dir_all(&base);
            assert!(
                output.status.success(),
                "child test failed: status={} stdout={} stderr={}",
                output.status,
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            let stdout = String::from_utf8_lossy(&output.stdout);
            assert!(
                stdout.contains("temp_workspace::tests::live_migration_preview_uses_db_dir_under_broken_env_temp ... ok")
                    && stdout.contains("1 passed"),
                "child test did not actually run: stdout={stdout}"
            );
            return;
        }

        let probe = std::env::temp_dir();
        assert!(
            !probe.is_dir(),
            "child env temp dir should be unusable, got {}",
            probe.display()
        );
        let db_dir = PathBuf::from(std::env::var_os("RSTAR_ITEM89_7B_DB_DIR").unwrap());
        let db_path = db_dir.join("ledger.db");
        {
            let conn = rusqlite::Connection::open(&db_path).unwrap();
            rstar_storage::migrate::migrate_up_to(&conn, 10).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name, rate_x1000, use, auto, custom, sort, deleted)
                 VALUES (0, 'CNY', '人民币', 1000, 1, 0, 0, 0, 0);
                 INSERT INTO books(id, name, currency_id) VALUES (1, 'Legacy Book', 0);
                 INSERT INTO accounts(id, book_id, type, name, currency_id) VALUES (1, 1, 0, 'Cash', 0);
                 INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id,
                                     currency_amount_cents, currency_rate_x1000, account_id, deleted)
                 VALUES (1, 1, 0, 1000, 1234, 0, NULL, 1000, 1, 0);",
            )
            .unwrap();
        }

        let preview = crate::api_impl::open::live_migration_preview(&db_path).unwrap();
        assert_eq!(preview.preview.source_schema_version, 10);
        assert_eq!(preview.expected.original_schema_version, 10);
        assert!(!db_dir.join(DEDICATED_TMP_DIR).exists());
    }

    #[test]
    fn live_migration_preview_cleans_workspace_when_preview_fails() {
        let base = test_base("failure-cleanup");
        let db_path = base.join("ledger.db");
        std::fs::write(&db_path, b"not a sqlite database").unwrap();

        assert!(crate::api_impl::open::live_migration_preview(&db_path).is_err());
        assert!(!base.join(DEDICATED_TMP_DIR).exists());
        let leftovers: Vec<_> = std::fs::read_dir(&base)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .filter(|name| name != "ledger.db")
            .collect();
        assert!(leftovers.is_empty(), "leftover temp entries: {leftovers:?}");
        let _ = std::fs::remove_dir_all(&base);
    }
}
