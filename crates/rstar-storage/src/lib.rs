//! rstar-storage — 存储层：SQLite(rusqlite) schema、迁移、领域仓储与种子数据。
//!
//! - schema：[`schema::SCHEMA_SQL`]（v1 全量建表，见 docs/research/app-data-model.md §7）；
//! - 迁移：[`migrate`]（`PRAGMA user_version` 单版本迁移框架）；
//! - 仓储：[`repo`]（每聚合一个 Repo，金额 i64 分、时间 i64 毫秒 UTC，ADR-8）；
//! - 种子：[`seed`]（建账默认数据，移植原 App `c3/h.java` 建账逻辑）。
//!
//! ObjectBox 导入器与 CSV 导入导出属 WP-02，另行实现于本 crate。

#[cfg(feature = "host-import")]
pub mod importer;

/// CSV 导出/导入（WP-10a）：列格式对齐原 App 模板，host + android 均可用。
pub mod backup;
/// B1：便携 `.rstar` 容器（WinZip AES-256 ZIP）。
pub mod backup_package;
pub mod csvio;
pub mod migrate;
/// F3-02：账单图片 ZIP 导出（含 manifest.csv）。
pub mod photo_export;
/// 云盘照片增量备份（ADR-0067）：引用扫描、meta、db-epoch 与显式删除日志。
pub mod photo_sync;
pub mod repo;
/// B2：`.rstar` 整组恢复（库 + 照片代 + 启动收敛）。
pub mod restore_bundle;
pub mod schema;
pub mod seed;
pub mod timeutil;
/// F3-02：六表 XLSX 导出（最小 OOXML，不引额外依赖）。
pub mod xlsx_export;
/// 小星记账导入（B1）：只读解析源文件，不写数据库、不碰 bridge。
pub mod xxjz_import;

use rusqlite::Connection;

/// 存储层错误。
#[derive(Debug, thiserror::Error)]
pub enum StorageError {
    /// rusqlite / SQLite 错误。
    #[error("数据库错误: {0}")]
    Db(#[from] rusqlite::Error),
    /// 文件系统 IO 错误（WP-10a CSV 导出/导入读写文件用）。
    #[error("文件 IO 错误: {0}")]
    Io(#[from] std::io::Error),
    /// 按主键取数时记录不存在。
    #[error("记录不存在: 表={1} id={0}")]
    NotFound(i64, &'static str),
    /// 数据非法（违反领域不变量）。
    #[error("非法数据: {0}")]
    Invalid(String),
}

/// 为连接设置运行时 pragma：文件库开 WAL，一律开外键与忙等待。
pub fn apply_pragmas(conn: &Connection, wal: bool) -> Result<(), StorageError> {
    if wal {
        // journal_mode 是查询型 pragma，用 query_row 取回确认
        let _: String = conn.query_row("PRAGMA journal_mode = WAL", [], |r| r.get(0))?;
    }
    conn.execute_batch("PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;")?;
    Ok(())
}

/// 打开（或创建）文件库：设置 pragma 并迁移到最新版本。
///
/// 不自动写入种子数据；新装首次建账由 UI 层显式调用 [`seed::seed_default_data`]。
pub fn open(path: &std::path::Path) -> Result<Connection, StorageError> {
    let conn = Connection::open(path)?;
    apply_pragmas(&conn, true)?;
    migrate::migrate(&conn)?;
    Ok(conn)
}

/// 打开内存库（测试/临时分析用）：设置 pragma 并迁移到最新版本。
pub fn open_memory() -> Result<Connection, StorageError> {
    let conn = Connection::open_in_memory()?;
    apply_pragmas(&conn, false)?;
    migrate::migrate(&conn)?;
    Ok(conn)
}

#[cfg(test)]
pub(crate) mod testutil {
    #![allow(clippy::unwrap_used)]
    //! 测试工具：内存库 + v1 schema + 建账种子数据。

    /// 建好 schema 并种入默认数据的内存库。
    pub(crate) fn seeded_conn() -> rusqlite::Connection {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        crate::migrate::migrate(&conn).unwrap();
        crate::seed::seed_default_data(&conn).unwrap();
        conn
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    /// ADR-0073：面板/自动记账的短连接也走 [`super::open`]，必须带 5 秒忙等待；
    /// 否则与主应用同时写库会立刻报 `database is locked`。
    #[test]
    fn open_sets_busy_timeout() {
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "rstar-busy-timeout-{}-{unique}.db",
            std::process::id()
        ));
        {
            let conn = super::open(&path).unwrap();
            let timeout: i64 = conn
                .query_row("PRAGMA busy_timeout", [], |row| row.get(0))
                .unwrap();
            assert_eq!(timeout, 5000);
        }
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }
}
