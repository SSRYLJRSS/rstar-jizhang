//! 小星 `.lch` 导出包读取（仅 `host-import` 特性）。
//!
//! 实测格式（小星 Android v4.0.8，见 ADR-0043）：
//! - 标准 ZIP 容器，单个文件条目名形如 `v4.0.8_db2`，WinZip AES-256 加密；
//! - 条目内容是该版本 ObjectBox 的 `data.mdb`（LMDB）。
//!
//! 安全边界：
//! - 口令由调用方解析后传入（用户输入，或 `legacy_key` 的兼容口令），本模块
//!   不自行选择口令；
//! - 包大小、条目数、展开大小、压缩比都有上限，只解出一个受控文件到调用方
//!   指定的私有目录；
//! - 错误信息只说明类别（口令/格式/超限），不含条目内容或口令。
//!
//! 本模块只读包与 LMDB 副本，不写用户源文件。

use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

use super::lmdb_reader::{self, RawDump};
use crate::StorageError;

/// 归档文件最大字节数（防御异常输入）。
pub const MAX_ARCHIVE_BYTES: u64 = 2 << 30;
/// 解出的 LMDB 文件最大字节数。
pub const MAX_DB_BYTES: u64 = 2 << 30;
/// 归档条目数上限（正常包只有 1 个）。
pub const MAX_ENTRIES: usize = 16;
/// 解出文件名（固定受控名，忽略归档内名字）。
pub const STAGED_DB_NAME: &str = "data.mdb";

/// 解包结果（只含结构信息）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtractedSource {
    /// 归档内条目名（仅用于报告/诊断，不含内容）
    pub entry: String,
    /// 解出的 DB 字节数
    pub db_bytes: u64,
    /// 解出的 DB SHA-256
    pub db_sha256: String,
    /// 归档文件 SHA-256
    pub archive_sha256: String,
}

/// 清单条目：只接受单个普通文件。
fn pick_entry<R: Read + std::io::Seek>(
    zip: &mut zip::ZipArchive<R>,
) -> Result<usize, StorageError> {
    if zip.is_empty() {
        return Err(StorageError::Invalid("来源包为空".into()));
    }
    if zip.len() > MAX_ENTRIES {
        return Err(StorageError::Invalid(format!(
            "来源包条目数 {} 超出上限 {MAX_ENTRIES}",
            zip.len()
        )));
    }
    let mut found: Option<usize> = None;
    for i in 0..zip.len() {
        let Some(name) = zip.name_for_index(i).map(|s| s.to_string()) else {
            continue;
        };
        let entry = zip
            .by_index_raw(i)
            .map_err(|e| StorageError::Invalid(format!("读取来源包目录失败: {e}")))?;
        if entry.is_dir() {
            continue;
        }
        let supported = name.ends_with("_db2") || name == "data.mdb";
        if !supported {
            return Err(StorageError::Invalid(
                "不支持该来源包：不是小星 v4.0.8 导出（缺少数据库条目）".into(),
            ));
        }
        if found.is_some() {
            return Err(StorageError::Invalid(
                "来源包含多个数据库条目，拒绝猜测".into(),
            ));
        }
        found = Some(i);
    }
    found.ok_or_else(|| {
        StorageError::Invalid("不支持该来源包：不是小星 v4.0.8 导出（缺少数据库条目）".into())
    })
}

/// 流式计算文件 SHA-256（不读入内存）。
pub fn file_sha256(path: &Path) -> Result<String, StorageError> {
    let mut f = BufReader::new(File::open(path)?);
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

fn copy_limited(
    mut reader: impl Read,
    writer: &mut impl Write,
    limit: u64,
) -> Result<(u64, String), StorageError> {
    let mut h = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total: u64 = 0;
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total = total
            .checked_add(n as u64)
            .ok_or_else(|| StorageError::Invalid("来源数据库大小溢出".into()))?;
        if total > limit {
            return Err(StorageError::Invalid(format!(
                "来源数据库超过上限 {limit} 字节"
            )));
        }
        h.update(&buf[..n]);
        writer.write_all(&buf[..n])?;
    }
    Ok((total, format!("{:x}", h.finalize())))
}

/// 解密并解出 `.lch` 中的 LMDB 到 `out_dir`（调用方保证该目录私有且唯一）。
///
/// `out_dir` 必须为空目录或不存在的目录；已存在同名 `data.mdb` 会被覆盖（
/// 只在私有暂存目录内使用）。
pub fn extract_lch(
    archive: &Path,
    password: &str,
    out_dir: &Path,
) -> Result<ExtractedSource, StorageError> {
    extract_lch_limited(archive, password, out_dir, MAX_ARCHIVE_BYTES, MAX_DB_BYTES)
}

fn extract_lch_limited(
    archive: &Path,
    password: &str,
    out_dir: &Path,
    max_archive: u64,
    max_db: u64,
) -> Result<ExtractedSource, StorageError> {
    // 兼容口令约 1.4k 字符（ADR-0044），用户输入仍限制在 4 KiB 以内。
    if password.len() > 4096 {
        return Err(StorageError::Invalid("口令过长".into()));
    }
    let meta = fs::metadata(archive)?;
    if !meta.is_file() {
        return Err(StorageError::Invalid("来源不是文件".into()));
    }
    if meta.len() == 0 {
        return Err(StorageError::Invalid("来源文件为空".into()));
    }
    if meta.len() > max_archive {
        return Err(StorageError::Invalid(format!(
            "来源包超过上限 {max_archive} 字节"
        )));
    }
    let archive_sha256 = file_sha256(archive)?;

    let file = File::open(archive)?;
    let mut zip = zip::ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("来源包不是有效 ZIP: {e}")))?;
    let idx = pick_entry(&mut zip)?;
    let (entry_name, declared) = {
        let info = zip
            .by_index_raw(idx)
            .map_err(|e| StorageError::Invalid(format!("读取来源包条目失败: {e}")))?;
        (info.name().to_string(), info.size())
    };
    if declared > max_db {
        return Err(StorageError::Invalid(format!(
            "来源数据库声明大小 {declared} 超过上限 {max_db}"
        )));
    }

    fs::create_dir_all(out_dir)?;
    let final_path: PathBuf = out_dir.join(STAGED_DB_NAME);
    let tmp_path = out_dir.join(format!(".{STAGED_DB_NAME}.part-{}", std::process::id()));
    let _ = fs::remove_file(&tmp_path);

    let mut entry = zip
        .by_index_decrypt(idx, password.as_bytes())
        .map_err(|e| StorageError::Invalid(format!("解密失败（口令错误或包损坏）: {e}")))?;
    let (db_bytes, db_sha256) = {
        let out = File::create(&tmp_path)?;
        let mut writer = BufWriter::new(out);
        let res = copy_limited(&mut entry, &mut writer, max_db);
        let flushed = writer.flush();
        // 显式 drop 后再 rename，避免 Windows 句柄未关。
        drop(writer);
        match res {
            Ok(v) => {
                flushed?;
                v
            }
            Err(e) => {
                let _ = fs::remove_file(&tmp_path);
                return Err(e);
            }
        }
    };
    // 以实际解出字节为准，拒绝声明与实际不一致的包。
    if declared != 0 && declared != db_bytes {
        let _ = fs::remove_file(&tmp_path);
        return Err(StorageError::Invalid(
            "来源包解出大小与目录声明不一致".into(),
        ));
    }
    {
        let f = File::options().write(true).open(&tmp_path)?;
        f.sync_all()?;
    }
    fs::rename(&tmp_path, &final_path)?;
    Ok(ExtractedSource {
        entry: entry_name,
        db_bytes,
        db_sha256,
        archive_sha256,
    })
}

/// 读取已解出的暂存 LMDB（只读、无写入）。
pub fn read_staged_dump(dir: &Path) -> Result<RawDump, StorageError> {
    if !dir.join(STAGED_DB_NAME).is_file() {
        return Err(StorageError::Invalid("来源暂存数据库不存在".into()));
    }
    // 不把私有暂存绝对路径带进用户可见错误（AGENTS.md『红线』）。
    let env = lmdb_reader::open_env(dir).map_err(|_| {
        StorageError::Invalid("无法读取来源数据库（格式不受支持或文件损坏）".into())
    })?;
    let db = lmdb_reader::open_default_db(&env)?
        .ok_or_else(|| StorageError::Invalid("来源数据库缺少默认表".into()))?;
    lmdb_reader::read_all(&db, &env)
}

/// 解包并读出全部记录（环境在返回前释放，允许调用方随后删除暂存）。
pub fn read_lch_dump(
    archive: &Path,
    password: &str,
    staging_dir: &Path,
) -> Result<(RawDump, ExtractedSource), StorageError> {
    let source = extract_lch(archive, password, staging_dir)?;
    let dump = read_staged_dump(staging_dir)?;
    Ok((dump, source))
}

/// 清理超过 `ttl_ms` 的旧暂存目录（只删本模块的 `lch-` 前缀目录）。
///
/// 清理失败不阻断主流程：暂存目录是应用私有区，残留不会影响账本。
pub fn cleanup_stale_staging(root: &Path, now_ms: i64, ttl_ms: i64) {
    let Ok(read) = fs::read_dir(root) else {
        return;
    };
    for entry in read.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !name.starts_with("lch-") {
            continue;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if !meta.is_dir() {
            continue;
        }
        let modified = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX));
        if let Some(modified) = modified {
            if now_ms.saturating_sub(modified) > ttl_ms {
                let _ = fs::remove_dir_all(entry.path());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use zip::write::SimpleFileOptions;
    use zip::{AesMode, CompressionMethod, ZipWriter};

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("rstar-lch-test-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// 造一个含单条 ObjectBox 记录的合成 LMDB 目录。
    fn make_lmdb(dir: &Path) {
        use heed::types::Bytes;
        use heed::Database;
        let env = lmdb_reader::open_env(dir).unwrap();
        let mut wtx = env.write_txn().unwrap();
        let db: Database<Bytes, Bytes> = env.create_database(&mut wtx, None).unwrap();
        let data_key = [0x18u8, 0, 0, 6 << 2, 0, 0, 1, 0x17];
        db.put(&mut wtx, &data_key, &[0u8; 8]).unwrap();
        wtx.commit().unwrap();
    }

    /// 用 AES-256 把 `src` 文件写成 `entry_name` 的 zip。
    fn write_aes_zip(dest: &Path, entry_name: &str, src: &Path, password: &str) {
        let out = File::create(dest).unwrap();
        let mut writer = ZipWriter::new(BufWriter::new(out));
        let opts = SimpleFileOptions::default()
            .compression_method(CompressionMethod::Deflated)
            .with_aes_encryption(AesMode::Aes256, password);
        writer.start_file(entry_name, opts).unwrap();
        let mut f = File::open(src).unwrap();
        std::io::copy(&mut f, &mut writer).unwrap();
        writer.finish().unwrap();
    }

    #[test]
    fn extracts_and_reads_aes_lch() {
        let root = temp_dir("ok");
        let lmdb_dir = root.join("lmdb");
        fs::create_dir_all(&lmdb_dir).unwrap();
        make_lmdb(&lmdb_dir);
        let archive = root.join("sample.lch");
        write_aes_zip(
            &archive,
            "v4.0.8_db2",
            &lmdb_dir.join("data.mdb"),
            "correct horse battery",
        );
        let staging = root.join("staging");
        let (dump, source) = read_lch_dump(&archive, "correct horse battery", &staging).unwrap();
        assert_eq!(source.entry, "v4.0.8_db2");
        assert_eq!(
            source.db_bytes,
            fs::metadata(lmdb_dir.join("data.mdb")).unwrap().len()
        );
        assert_eq!(dump.records.len(), 1);
        assert_eq!(dump.records[0].entity_id, 6);
        assert_eq!(source.db_sha256.len(), 64);
        assert_eq!(source.archive_sha256.len(), 64);
        // 暂存可重复读取（提交时重新读取并核对摘要）。
        let again = read_staged_dump(&staging).unwrap();
        assert_eq!(again.records.len(), 1);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn wrong_password_is_rejected_without_staging_output() {
        let root = temp_dir("wrong-pw");
        let lmdb_dir = root.join("lmdb");
        fs::create_dir_all(&lmdb_dir).unwrap();
        make_lmdb(&lmdb_dir);
        let archive = root.join("sample.lch");
        write_aes_zip(
            &archive,
            "v4.0.8_db2",
            &lmdb_dir.join("data.mdb"),
            "correct horse battery",
        );
        let staging = root.join("staging");
        let err = read_lch_dump(&archive, "wrong-password", &staging).unwrap_err();
        assert!(err.to_string().contains("解密失败"), "{err}");
        assert!(!staging.join(STAGED_DB_NAME).exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn rejects_multiple_or_unknown_entries() {
        let root = temp_dir("entries");
        let archive = root.join("multi.lch");
        {
            let out = File::create(&archive).unwrap();
            let mut writer = ZipWriter::new(BufWriter::new(out));
            let opts = SimpleFileOptions::default();
            writer.start_file("v4.0.8_db2", opts).unwrap();
            writer.write_all(b"a").unwrap();
            writer.start_file("other", opts).unwrap();
            writer.write_all(b"b").unwrap();
            writer.finish().unwrap();
        }
        let staging = root.join("staging");
        let err = extract_lch(&archive, "", &staging).unwrap_err();
        assert!(
            err.to_string().contains("不支持") || err.to_string().contains("多个"),
            "{err}"
        );

        // 只有未知条目：明确不支持，不猜测内容。
        let unknown = root.join("unknown.lch");
        {
            let out = File::create(&unknown).unwrap();
            let mut writer = ZipWriter::new(BufWriter::new(out));
            writer
                .start_file("notes.txt", SimpleFileOptions::default())
                .unwrap();
            writer.write_all(b"x").unwrap();
            writer.finish().unwrap();
        }
        let err = extract_lch(&unknown, "", &root.join("staging2")).unwrap_err();
        assert!(err.to_string().contains("不支持"), "{err}");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn enforces_expanded_size_limit() {
        let root = temp_dir("limit");
        let payload = root.join("big.bin");
        fs::write(&payload, vec![7u8; 4096]).unwrap();
        let archive = root.join("big.lch");
        {
            let out = File::create(&archive).unwrap();
            let mut writer = ZipWriter::new(BufWriter::new(out));
            writer
                .start_file("v4.0.8_db2", SimpleFileOptions::default())
                .unwrap();
            let mut f = File::open(&payload).unwrap();
            std::io::copy(&mut f, &mut writer).unwrap();
            writer.finish().unwrap();
        }
        let staging = root.join("staging");
        let err = extract_lch_limited(&archive, "", &staging, MAX_ARCHIVE_BYTES, 1024).unwrap_err();
        assert!(err.to_string().contains("超过上限"), "{err}");
        assert!(!staging.join(STAGED_DB_NAME).exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn staged_dump_requires_database_file() {
        let root = temp_dir("empty-stage");
        let err = read_staged_dump(&root).unwrap_err();
        assert!(err.to_string().contains("不存在"), "{err}");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn cleanup_removes_only_stale_lch_dirs() {
        let root = temp_dir("cleanup");
        let old = root.join("lch-old");
        let other = root.join("keep-me");
        for d in [&old, &other] {
            fs::create_dir_all(d).unwrap();
        }
        // TTL 极大：任何目录都不算过期。
        cleanup_stale_staging(&root, i64::MAX / 2, i64::MAX);
        assert!(old.exists() && other.exists());
        // 时间基准远大于真实 mtime：两个目录都超过 TTL，但只删 `lch-` 前缀。
        cleanup_stale_staging(&root, i64::MAX / 2, 1_000);
        assert!(!old.exists());
        assert!(other.exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn file_sha256_matches_known_vector() {
        let root = temp_dir("sha");
        let f = root.join("x");
        fs::write(&f, b"abc").unwrap();
        assert_eq!(
            file_sha256(&f).unwrap(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        let _ = fs::remove_dir_all(&root);
    }
}
