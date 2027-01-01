//! rstar-storage — 存储层：SQLite(rusqlite) schema、迁移、领域仓储与种子数据。
//!
//! - schema：[`schema::SCHEMA_SQL`]（v1 全量建表，见历史数据模型调研，内部文档已清理）；
//! - 迁移：[`migrate`]（`PRAGMA user_version` 单版本迁移框架）；
//! - 仓储：[`repo`]（每聚合一个 Repo，金额 i64 分、时间 i64 毫秒 UTC，ADR-8）；
//! - 种子：[`seed`]（建账默认数据，移植原 App `c3/h.java` 建账逻辑）。

/// 账户初始化包（rstar-account-init-v1，ADR-0097）。
pub mod account_init;
/// 备份与恢复。
pub mod backup;
/// B1：便携 `.rstar` 容器（WinZip AES-256 ZIP）。
pub mod backup_package;
/// B2：`.rstar` v5 分域容器（严格 JSON manifest、`settings/prefs.json`、prefs 读写）。
pub mod backup_v5;
/// B2：`configs` 三分类唯一状态机与设置偏好（ADR-0112 §2）。
pub mod config_domain;
/// 标准 18 列 CSV 导入导出与导入批次撤销。
pub mod csvio;
/// 导出前只读预检（ADR-0095 §7）。
pub mod export_preflight;
/// 只读预检与确认跳过提交（ADR-0096）。
pub mod import_preflight;
/// 统一标准账单包 `ledger-package-v1` 导入引擎（ADR-0107）。
pub mod ledger_package;
/// 统一标准账单包 `ledger-package-v1` 导出引擎（ADR-0107）。
pub mod ledger_package_export;
pub mod legacy_v12;
pub mod migrate;
pub mod migrate_v12;
pub mod migrate_v13;
/// `photo-package-v1` 带图片账单包导出引擎（ADR-0092）。
pub mod photo_export_package;
/// `photo-package-v1` 带图片账单包导入引擎（ADR-0092，仅导入）。
pub mod photo_package;
/// 云盘照片增量备份（ADR-0067）：引用扫描、meta、db-epoch 与显式删除日志。
pub mod photo_sync;
pub mod repo;
/// B2：`.rstar` 整组恢复（库 + 照片代 + 启动收敛）。
pub mod restore_bundle;
/// B2：`.rstar` v5 选域恢复、journal v3 与外部照片挂载（ADR-0112 §3）。
pub mod restore_v5;
pub mod schema;
pub mod seed;
/// 标准 18 列 CSV/XLSX 统一导入引擎（ADR-0088）。
pub mod tabular_import;
/// 标准 29 列 v2 解析、校验与入库（ADR-0095）。
pub mod tabular_v2;
pub mod timeutil;
/// 标准 18 列单表 XLSX 导出（最小 OOXML，不引额外依赖）。
pub mod xlsx_export;
/// 标准 18 列单表 XLSX 导入（基于既有 `zip`，纯 Rust）。
pub mod xlsx_import;

pub use export_preflight::{export_preflight, ExportIssue, ExportPreflight, ExportScope};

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
    /// 迁移预览与当前实际数据不一致（令牌/摘要/删除集合变化）。
    #[error("MIGRATION_ERR:preview_changed: 迁移预览与当前数据不一致")]
    PreviewChanged,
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

/// 只读探测数据库 schema 版本（零写入：不创建文件、不产生 `-wal`/`-shm`）。
///
/// 主库读 SQLite 文件头 `user_version`；存在未 checkpoint 的 WAL 时按 WAL 帧
/// 解析最后一个已提交事务的 page 1 版本（纯文件读，不打开 SQLite 连接）。
/// 文件不存在或为空返回 0。
pub fn peek_version(path: &std::path::Path) -> Result<i32, StorageError> {
    use std::io::Read;
    let meta = match std::fs::metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(0),
        Err(e) => return Err(e.into()),
    };
    if !meta.is_file() {
        return Err(StorageError::Invalid("数据库路径不是文件".into()));
    }
    if meta.len() == 0 {
        return Ok(0);
    }
    if meta.len() < 100 {
        return Err(StorageError::Invalid("不是 SQLite 数据库文件".into()));
    }
    let mut header = [0u8; 100];
    {
        let mut file = std::fs::File::open(path)?;
        file.read_exact(&mut header)?;
    }
    if &header[0..16] != b"SQLite format 3\x00" {
        return Err(StorageError::Invalid("不是 SQLite 数据库文件".into()));
    }
    let page_size = match u16::from_be_bytes([header[16], header[17]]) {
        1 => 65536usize,
        n if n >= 512 => usize::from(n),
        _ => return Err(StorageError::Invalid("SQLite 页大小非法".into())),
    };
    let main_uv = i32::from_be_bytes([header[60], header[61], header[62], header[63]]);

    let mut wal_path = path.as_os_str().to_os_string();
    wal_path.push("-wal");
    let wal_path = std::path::PathBuf::from(wal_path);
    let Ok(wal_meta) = std::fs::metadata(&wal_path) else {
        return Ok(main_uv);
    };
    if !wal_meta.is_file() || wal_meta.len() < 32 {
        return Ok(main_uv);
    }
    let mut wal = std::fs::File::open(&wal_path)?;
    let mut wal_header = [0u8; 32];
    if wal.read_exact(&mut wal_header).is_err() {
        return Ok(main_uv);
    }
    let magic = u32::from_be_bytes([wal_header[0], wal_header[1], wal_header[2], wal_header[3]]);
    if magic != 0x377f_0682 && magic != 0x377f_0683 {
        return Ok(main_uv);
    }
    let big_endian = magic == 0x377f_0683;
    let wal_cksum = |bytes: &[u8], mut s1: u32, mut s2: u32| -> (u32, u32) {
        let mut i = 0;
        while i + 8 <= bytes.len() {
            let (w0, w1) = if big_endian {
                (
                    u32::from_be_bytes([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]]),
                    u32::from_be_bytes([bytes[i + 4], bytes[i + 5], bytes[i + 6], bytes[i + 7]]),
                )
            } else {
                (
                    u32::from_le_bytes([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]]),
                    u32::from_le_bytes([bytes[i + 4], bytes[i + 5], bytes[i + 6], bytes[i + 7]]),
                )
            };
            s1 = s1.wrapping_add(w0).wrapping_add(s2);
            s2 = s2.wrapping_add(w1).wrapping_add(s1);
            i += 8;
        }
        (s1, s2)
    };
    let (hdr_s1, hdr_s2) = wal_cksum(&wal_header[0..24], 0, 0);
    let stored_hdr_s1 = u32::from_be_bytes([
        wal_header[24],
        wal_header[25],
        wal_header[26],
        wal_header[27],
    ]);
    let stored_hdr_s2 = u32::from_be_bytes([
        wal_header[28],
        wal_header[29],
        wal_header[30],
        wal_header[31],
    ]);
    if hdr_s1 != stored_hdr_s1 || hdr_s2 != stored_hdr_s2 {
        return Ok(main_uv);
    }
    let wal_page_size =
        u32::from_be_bytes([wal_header[8], wal_header[9], wal_header[10], wal_header[11]]) as usize;
    if wal_page_size != page_size {
        return Err(StorageError::Invalid(
            "WAL 页大小与主库不一致（拒绝写入，请手动检查）".into(),
        ));
    }
    let salt1 = &wal_header[16..20];
    let salt2 = &wal_header[20..24];
    let mut run_s1 = hdr_s1;
    let mut run_s2 = hdr_s2;
    let mut committed_page1: Option<Vec<u8>> = None;
    let mut staged_page1: Option<Vec<u8>> = None;
    let mut frame_header = [0u8; 24];
    let mut page_buf = vec![0u8; page_size];
    loop {
        match wal.read_exact(&mut frame_header) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(e) => return Err(e.into()),
        }
        if &frame_header[8..12] != salt1 || &frame_header[12..16] != salt2 {
            break;
        }
        let page_no = u32::from_be_bytes([
            frame_header[0],
            frame_header[1],
            frame_header[2],
            frame_header[3],
        ]);
        let db_size = u32::from_be_bytes([
            frame_header[4],
            frame_header[5],
            frame_header[6],
            frame_header[7],
        ]);
        match wal.read_exact(&mut page_buf) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(e) => return Err(e.into()),
        }
        let (s1, s2) = wal_cksum(&frame_header[0..8], run_s1, run_s2);
        let (s1, s2) = wal_cksum(&page_buf, s1, s2);
        let expected_s1 = u32::from_be_bytes([
            frame_header[16],
            frame_header[17],
            frame_header[18],
            frame_header[19],
        ]);
        let expected_s2 = u32::from_be_bytes([
            frame_header[20],
            frame_header[21],
            frame_header[22],
            frame_header[23],
        ]);
        if s1 != expected_s1 || s2 != expected_s2 {
            break;
        }
        run_s1 = s1;
        run_s2 = s2;
        if page_no == 1 {
            staged_page1 = Some(page_buf.clone());
        }
        if db_size != 0 {
            if let Some(page) = staged_page1.take() {
                committed_page1 = Some(page);
            }
        }
    }
    if let Some(page) = committed_page1 {
        Ok(i32::from_be_bytes([page[60], page[61], page[62], page[63]]))
    } else {
        Ok(main_uv)
    }
}

/// 安全打开已有文件库（只读版本检查闸门）。
///
/// 仅 `user_version == 13` 时打开并 apply pragmas；`1..=12` 返回
/// `MIGRATION_ERR:pending:` 且零写入；`> 13` 返回 `MIGRATION_ERR:future_version:`；
/// 不存在/空/版本 0 不创建文件、不产生 `-wal`/`-shm`，交给显式 `open_new`。
/// 新库初始化用 [`open_new`]；已确认迁移用 [`open_confirmed_migration`]。
pub fn open(path: &std::path::Path) -> Result<Connection, StorageError> {
    let version = peek_version(path)?;
    match version {
        13 => {
            let conn = Connection::open(path)?;
            apply_pragmas(&conn, true)?;
            Ok(conn)
        }
        1..=12 => Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:pending: 数据库版本 {version}，需先完成 v13 迁移"
        ))),
        v if v > 13 => Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:future_version: 数据库版本 {v} 高于当前支持的 {}",
            migrate::SCHEMA_VERSION
        ))),
        _ => Err(StorageError::Invalid(
            "MIGRATION_ERR:invalid_target: 数据库未初始化或版本为 0，新库请使用 open_new".into(),
        )),
    }
}

/// 显式新库初始化：仅不存在/空库/测试 fresh 使用。
///
/// 创建/打开 → apply pragmas → `migrate()` 包装到 v13；已有版本库拒绝。
pub fn open_new(path: &std::path::Path) -> Result<Connection, StorageError> {
    if path.exists() {
        let version = peek_version(path)?;
        if version != 0 {
            return Err(StorageError::Invalid(format!(
                "MIGRATION_ERR:invalid_target: open_new 仅用于不存在或空库，当前版本 {version}"
            )));
        }
    }
    let conn = Connection::open(path)?;
    apply_pragmas(&conn, true)?;
    migrate::migrate(&conn)?;
    Ok(conn)
}

/// 显式授权迁移连接：只 apply pragmas，不自动迁移。
///
/// 供 bridge `confirm_migration`/恢复沙箱/测试夹具；调用方按
/// `migrate_candidate_with_expected`/事务内 `migrate_with_expected` 规则执行。
pub fn open_confirmed_migration(path: &std::path::Path) -> Result<Connection, StorageError> {
    let conn = Connection::open(path)?;
    apply_pragmas(&conn, true)?;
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

    /// 测试用打开：不存在则显式新库，已存在则走安全闸门。
    pub(crate) fn test_open(
        path: &std::path::Path,
    ) -> Result<rusqlite::Connection, crate::StorageError> {
        if path.exists() {
            crate::open(path)
        } else {
            crate::open_new(path)
        }
    }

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
            let conn = super::open_new(&path).unwrap();
            let timeout: i64 = conn
                .query_row("PRAGMA busy_timeout", [], |row| row.get(0))
                .unwrap();
            assert_eq!(timeout, 5000);
        }
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }

    #[test]
    fn peek_version_validates_wal_checksum_and_ignores_corrupt_frame() {
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path =
            std::env::temp_dir().join(format!("rstar-peek-wal-{}-{unique}.db", std::process::id()));
        let wal_path = std::path::PathBuf::from(format!("{}-wal", path.display()));
        {
            // 先创建并 checkpoint 一个 user_version=12 的 WAL 库，再保持连接打开写入 user_version=99 帧。
            let conn = super::open_new(&path).unwrap();
            conn.execute_batch("PRAGMA user_version = 12; PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
            conn.execute_batch("PRAGMA user_version = 99;").unwrap();
            // 合法 WAL 校验和帧应被正确读取为 99
            assert_eq!(super::peek_version(&path).unwrap(), 99);
            // 破坏 WAL 帧体（不改校验和）：peek_version 必须忽略坏帧回落主库版本 12
            let mut wal = std::fs::read(&wal_path).unwrap();
            if wal.len() > 64 {
                wal[64] ^= 0xFF;
                std::fs::write(&wal_path, &wal).unwrap();
                assert_eq!(super::peek_version(&path).unwrap(), 12);
            }
        }
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }
}
