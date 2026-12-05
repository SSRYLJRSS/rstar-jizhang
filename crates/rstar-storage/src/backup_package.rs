//! B1：便携备份容器 `.rstar`（WinZip AES-256 ZIP）。
//!
//! 格式（ADR-0039 批准记录 / `02-backup-restore.md` B1）：
//! - 标准 WinZip AES-256（AE-2）ZIP，不是 ZipCrypto、普通 ZIP 或自定义字节串；
//! - 每个条目独立随机盐/认证码；条目名在中央目录可见（只放受控名）；
//! - 条目固定为 `manifest.txt`、`db.sqlite`、`photos/NNNNNNNN.bin`；
//! - manifest 自身也加密，记录版本、创建时间、DB/照片的字节数与 SHA-256；
//! - 写包前先把源库 `VACUUM INTO` 私有副本，删除 `alipan_` 前缀配置，再
//!   `VACUUM INTO` 干净文件；不把 token/secret/verifier 带进包。
//!
//! 本模块只做容器读写与验证，不接恢复按钮、不改主库（B2 再接）。
//! 所有错误信息只含条目名/校验类别，不含业务内容或口令。

use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{AesMode, CompressionMethod, ZipArchive, ZipWriter};

use crate::StorageError;

/// 容器版本（与 DB schema 版本独立）。
pub const PACKAGE_VERSION: u32 = 1;
/// 明文容器版本（ADR-0050：v2 显式标记 `encryption=none`）。
pub const PACKAGE_VERSION_PLAIN: u32 = 2;
/// manifest 条目名。
pub const MANIFEST_ENTRY: &str = "manifest.txt";
/// DB 条目名。
pub const DB_ENTRY: &str = "db.sqlite";
/// manifest 最大字节数（防御异常输入）。
pub const MAX_MANIFEST_BYTES: u64 = 1 << 20;
/// DB 最大字节数（与 B1 的展开上限一致；超出拒绝）。
pub const MAX_DB_BYTES: u64 = 512 << 20;
/// 单张照片最大字节数。
pub const MAX_PHOTO_BYTES: u64 = 64 << 20;
/// 照片数量上限。
pub const MAX_PHOTOS: usize = 1000;
/// 解包总字节数上限（DB + 照片）。
pub const MAX_TOTAL_BYTES: u64 = 1024 << 20;
/// 口令最短长度（字符数；B1 要求强口令，UI 还要二次确认）。
pub const MIN_PASSWORD_CHARS: usize = 8;

/// 写入包时的一张照片：`key` 是调用方的逻辑标识（可含路径/业务名），只写入
/// **加密的 manifest**；ZIP 条目名固定为 `photos/NNNNNNNN.bin`。
#[derive(Debug, Clone, Copy)]
pub struct PhotoInput<'a> {
    /// 逻辑标识（同一包内唯一；不得含控制字符）
    pub key: &'a str,
    /// 原始字节（本模块不校验图片格式，只校验大小/哈希）
    pub bytes: &'a [u8],
}

/// manifest 中的一张照片。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoEntry {
    /// ZIP 条目名（受控名）
    pub entry: String,
    /// 调用方逻辑标识（加密 manifest 内）
    pub key: String,
    /// 字节数
    pub size: u64,
    /// SHA-256 小写十六进制
    pub sha256: String,
}

/// 已解析/已生成的包清单。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackageManifest {
    /// 容器版本
    pub version: u32,
    /// 创建时间（毫秒 UTC；由调用方传入，便于确定性测试）
    pub created_ms: i64,
    /// DB 条目名（固定）
    pub db_entry: String,
    /// DB 字节数
    pub db_size: u64,
    /// DB SHA-256 小写十六进制
    pub db_sha256: String,
    /// 是否 AES-256 加密（v1 恒 true；v2 `encryption=none` 为 false）
    pub encrypted: bool,
    /// 照片清单
    pub photos: Vec<PhotoEntry>,
}

/// 写包结果：清单 + 输出路径。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WrittenPackage {
    /// 输出文件
    pub path: PathBuf,
    /// 清单
    pub manifest: PackageManifest,
}

/// 临时目录守卫：成功/失败都清理（不清理用户源文件）。
struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn scratch_dir(near: &Path) -> Result<Scratch, StorageError> {
    let parent = near.parent().unwrap_or_else(|| Path::new("."));
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = parent.join(format!(".rstar-work-{}-{nanos}", std::process::id()));
    fs::create_dir_all(&dir)?;
    Ok(Scratch(dir))
}

/// 生成便携包。`source_db` 只读打开，所有清洗都在临时副本上完成。
///
/// `out` 必须位于可写目录；写入先落同目录临时文件，`sync_all` 后 rename。
pub fn write_package(
    source_db: &Path,
    photos: &[PhotoInput<'_>],
    out: &Path,
    password: Option<&str>,
    created_ms: i64,
) -> Result<WrittenPackage, StorageError> {
    if let Some(password) = password {
        validate_password(password)?;
    }
    validate_photos(photos)?;
    ensure_sqlite_file(source_db)?;

    let scratch = scratch_dir(out)?;
    let raw_copy = scratch.0.join("raw.db");
    let clean_copy = scratch.0.join("clean.db");

    // 1) 一致性快照（只读源库 + VACUUM INTO 私有副本）
    {
        let src = Connection::open_with_flags(source_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        src.execute("VACUUM INTO ?1", [path_str(&raw_copy)?])?;
    }
    // 2) 删除本机云凭据（B11：alipan_ 前缀全部键），再 VACUUM 成干净文件
    {
        let conn = Connection::open(&raw_copy)?;
        conn.execute(
            "DELETE FROM configs WHERE substr(key, 1, 7) = 'alipan_'",
            [],
        )?;
        let left: i64 = conn.query_row(
            "SELECT COUNT(*) FROM configs WHERE substr(key, 1, 7) = 'alipan_'",
            [],
            |r| r.get(0),
        )?;
        if left != 0 {
            return Err(StorageError::Invalid("云凭据清理失败".into()));
        }
        conn.execute("VACUUM INTO ?1", [path_str(&clean_copy)?])?;
    }
    {
        let conn = Connection::open(&clean_copy)?;
        let integrity: String = conn.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
        if !integrity.eq_ignore_ascii_case("ok") {
            return Err(StorageError::Invalid(format!(
                "便携副本完整性校验失败：{integrity}"
            )));
        }
    }

    // 3) 计算 DB 摘要
    let (db_size, db_sha256) = hash_file(&clean_copy, MAX_DB_BYTES)?;
    if db_size == 0 {
        return Err(StorageError::Invalid("源库为空".into()));
    }

    // 4) 照片清单（受控条目名）
    let mut photo_entries = Vec::with_capacity(photos.len());
    let mut total = db_size;
    for (i, p) in photos.iter().enumerate() {
        let (size, sha) = hash_bytes(p.bytes);
        total = total
            .checked_add(size)
            .ok_or_else(|| StorageError::Invalid("包体积溢出".into()))?;
        if total > MAX_TOTAL_BYTES {
            return Err(StorageError::Invalid("备份包总大小超限".into()));
        }
        photo_entries.push(PhotoEntry {
            entry: format!("photos/{i:08}.bin"),
            key: p.key.to_string(),
            size,
            sha256: sha,
        });
    }
    let encrypted = password.is_some();
    let manifest = PackageManifest {
        version: if encrypted {
            PACKAGE_VERSION
        } else {
            PACKAGE_VERSION_PLAIN
        },
        created_ms,
        db_entry: DB_ENTRY.to_string(),
        db_size,
        db_sha256,
        encrypted,
        photos: photo_entries,
    };
    let manifest_text = manifest_to_text(&manifest);

    // 5) 写 ZIP（同目录临时文件 → rename）；加密与明文条目互斥。
    let tmp_out = scratch.0.join("package.rstar");
    {
        let f = File::create(&tmp_out)?;
        let mut writer = ZipWriter::new(BufWriter::new(f));
        if let Some(password) = password {
            write_encrypted(
                &mut writer,
                MANIFEST_ENTRY,
                manifest_text.as_bytes(),
                password,
            )?;
            write_file_encrypted(&mut writer, DB_ENTRY, &clean_copy, password)?;
            for (i, p) in photos.iter().enumerate() {
                write_encrypted(
                    &mut writer,
                    &format!("photos/{i:08}.bin"),
                    p.bytes,
                    password,
                )?;
            }
        } else {
            write_plain(&mut writer, MANIFEST_ENTRY, manifest_text.as_bytes())?;
            write_file_plain(&mut writer, DB_ENTRY, &clean_copy)?;
            for (i, p) in photos.iter().enumerate() {
                write_plain(&mut writer, &format!("photos/{i:08}.bin"), p.bytes)?;
            }
        }
        let mut buf = writer
            .finish()
            .map_err(|e| StorageError::Invalid(format!("ZIP 收尾失败: {e}")))?;
        buf.flush()?;
        // Windows 上对只读句柄 FlushFileBuffers 会拒绝；这里用写句柄。
        buf.get_ref().sync_all()?;
    }
    if out.exists() {
        fs::remove_file(out)?;
    }
    fs::rename(&tmp_out, out)?;
    Ok(WrittenPackage {
        path: out.to_path_buf(),
        manifest,
    })
}

/// 验证包：逐条目检查加密模式、受控名、大小与 SHA-256。
///
/// v1（`encryption` 缺省）= 全部 AES-256，必须提供口令；
/// v2（`encryption=none`）= 全部明文，不要求口令。
/// 混合条目、旧格式被改写、未知键一律拒绝。
pub fn verify_package(
    path: &Path,
    password: Option<&str>,
) -> Result<PackageManifest, StorageError> {
    let file = File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("不是有效 ZIP: {e}")))?;
    if zip.len() > MAX_PHOTOS + 2 {
        return Err(StorageError::Invalid("条目数量超限".into()));
    }

    // 第一遍：先探测 manifest 条目的加密模式，再决定是否要求口令。
    let manifest_idx = find_entry(&zip, MANIFEST_ENTRY)?;
    let manifest_mode = entry_mode(&mut zip, manifest_idx)?;
    if manifest_mode == EntryMode::Aes256 && password.is_none() {
        return Err(StorageError::Invalid("该备份已加密，需要输入密码".into()));
    }
    if manifest_mode == EntryMode::Aes256 {
        validate_password(password.unwrap_or_default())?;
    }
    let pw = password.unwrap_or_default().as_bytes();
    let manifest_text = read_entry_to_string(&mut zip, manifest_idx, pw, MAX_MANIFEST_BYTES)?;
    let manifest = parse_manifest(&manifest_text)?;
    if manifest.encrypted != (manifest_mode == EntryMode::Aes256) {
        return Err(StorageError::Invalid(
            "manifest 与条目加密状态不一致".into(),
        ));
    }

    // 期望条目集合
    let mut expected: HashMap<String, (u64, &str)> = HashMap::new();
    expected.insert(
        manifest.db_entry.clone(),
        (manifest.db_size, manifest.db_sha256.as_str()),
    );
    for p in &manifest.photos {
        if expected
            .insert(p.entry.clone(), (p.size, p.sha256.as_str()))
            .is_some()
        {
            return Err(StorageError::Invalid("manifest 条目重复".into()));
        }
    }

    // 第二遍：所有条目必须在期望集合内且与 manifest 同一加密模式。
    let mut seen = HashSet::new();
    for i in 0..zip.len() {
        let name = zip
            .name_for_index(i)
            .ok_or_else(|| StorageError::Invalid("条目名缺失".into()))?
            .to_string();
        if name == MANIFEST_ENTRY {
            continue;
        }
        if !seen.insert(name.clone()) {
            return Err(StorageError::Invalid("ZIP 条目重复".into()));
        }
        let Some(&(size, sha)) = expected.get(&name) else {
            return Err(StorageError::Invalid(format!("未知条目：{name}")));
        };
        if entry_mode(&mut zip, i)? != manifest_mode {
            return Err(StorageError::Invalid("同一包内加密状态不一致".into()));
        }
        let (got_size, got_sha) = hash_zip_entry(&mut zip, i, pw, size)?;
        if got_size != size || got_sha != sha {
            return Err(StorageError::Invalid(format!(
                "条目校验失败（大小或 SHA-256 不符）：{name}"
            )));
        }
    }
    if seen.len() != expected.len() {
        return Err(StorageError::Invalid("manifest 声明的条目缺失".into()));
    }
    Ok(manifest)
}

/// 只读探测包是否需要口令（不验证内容，供 UI 决定是否弹密码框）。
pub fn package_is_encrypted(path: &Path) -> Result<bool, StorageError> {
    let file = File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("不是有效 ZIP: {e}")))?;
    let idx = find_entry(&zip, MANIFEST_ENTRY)?;
    Ok(entry_mode(&mut zip, idx)? == EntryMode::Aes256)
}

/// 提取全部照片到全新目录（B2 恢复用）。
///
/// 先完整验证包，再按 manifest 顺序逐张解密、限长、校验 SHA-256；任一失败
/// 返回错误并保留已写文件供调用方整体清理（目录必须是本次新建的私有暂存）。
pub fn extract_photos(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
) -> Result<Vec<PhotoEntry>, StorageError> {
    let manifest = verify_package(path, password)?;
    let pw = password.unwrap_or_default().as_bytes();
    let file = File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("不是有效 ZIP: {e}")))?;
    fs::create_dir_all(out_dir)?;
    let mut photos = manifest.photos.clone();
    photos.sort_by(|a, b| a.entry.cmp(&b.entry));
    for p in &photos {
        let rel = safe_photo_key(&p.key)?;
        let idx = find_entry(&zip, &p.entry)?;
        let dest = out_dir.join(rel);
        if let Some(parent) = dest.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut out = BufWriter::new(File::create(&dest)?);
        let mut hasher = Sha256::new();
        let mut written = 0u64;
        {
            let mut entry = zip
                .by_index_decrypt(idx, pw)
                .map_err(|e| StorageError::Invalid(format!("解密照片失败: {e}")))?;
            let mut buf = [0u8; 64 * 1024];
            loop {
                let n = entry.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                written += n as u64;
                if written > p.size || written > MAX_PHOTO_BYTES {
                    let _ = fs::remove_file(&dest);
                    return Err(StorageError::Invalid("照片展开大小超限".into()));
                }
                hasher.update(&buf[..n]);
                out.write_all(&buf[..n])?;
            }
        }
        out.flush()?;
        out.get_ref().sync_all()?;
        drop(out);
        if written != p.size || hex(&hasher.finalize()) != p.sha256 {
            let _ = fs::remove_file(&dest);
            return Err(StorageError::Invalid(
                "照片校验失败（大小或 SHA-256 不符）".into(),
            ));
        }
    }
    Ok(photos)
}

/// manifest 逻辑照片键 → 受控相对路径（`book_1/x.jpg`）。
///
/// 只允许 `/` 分隔的非空普通段；拒绝绝对路径、`..`、反斜杠与控制字符，
/// 保证解包不会逃出照片代目录（ADR-0050 D3）。
fn safe_photo_key(key: &str) -> Result<PathBuf, StorageError> {
    if key.is_empty() || key.len() > 256 || key.contains('\\') || key.starts_with('/') {
        return Err(StorageError::Invalid("照片键非法".into()));
    }
    let mut out = PathBuf::new();
    for part in key.split('/') {
        if part.is_empty() || part == "." || part == ".." || part.chars().any(|c| c.is_control()) {
            return Err(StorageError::Invalid("照片键非法".into()));
        }
        out.push(part);
    }
    Ok(out)
}

/// 提取 DB 到 `out_db`（先完整验证，再原子落盘）。照片不在此步解出。
pub fn extract_database(
    path: &Path,
    password: Option<&str>,
    out_db: &Path,
) -> Result<PackageManifest, StorageError> {
    let manifest = verify_package(path, password)?;
    let pw = password.unwrap_or_default().as_bytes();
    let file = File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("不是有效 ZIP: {e}")))?;
    let idx = find_entry(&zip, &manifest.db_entry)?;

    let parent = out_db.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)?;
    let tmp = parent.join(format!(
        ".rstar-db-{}-{}",
        std::process::id(),
        manifest.created_ms
    ));
    let mut out = BufWriter::new(File::create(&tmp)?);
    let mut hasher = Sha256::new();
    let mut written = 0u64;
    {
        let mut entry = zip
            .by_index_decrypt(idx, pw)
            .map_err(|e| StorageError::Invalid(format!("解密 DB 失败: {e}")))?;
        let mut buf = [0u8; 64 * 1024];
        loop {
            let n = entry.read(&mut buf)?;
            if n == 0 {
                break;
            }
            written += n as u64;
            if written > manifest.db_size || written > MAX_DB_BYTES {
                let _ = fs::remove_file(&tmp);
                return Err(StorageError::Invalid("DB 展开大小超限".into()));
            }
            hasher.update(&buf[..n]);
            out.write_all(&buf[..n])?;
        }
    }
    out.flush()?;
    out.get_ref().sync_all()?;
    drop(out);
    if written != manifest.db_size || hex(&hasher.finalize()) != manifest.db_sha256 {
        let _ = fs::remove_file(&tmp);
        return Err(StorageError::Invalid("DB 校验失败".into()));
    }
    if out_db.exists() {
        fs::remove_file(out_db)?;
    }
    fs::rename(&tmp, out_db)?;
    Ok(manifest)
}

// ---------- 内部辅助 ----------

fn validate_password(password: &str) -> Result<(), StorageError> {
    if password.trim().is_empty() || password.chars().count() < MIN_PASSWORD_CHARS {
        return Err(StorageError::Invalid(format!(
            "备份口令至少 {MIN_PASSWORD_CHARS} 个字符"
        )));
    }
    Ok(())
}

fn validate_photos(photos: &[PhotoInput<'_>]) -> Result<(), StorageError> {
    if photos.len() > MAX_PHOTOS {
        return Err(StorageError::Invalid("照片数量超限".into()));
    }
    let mut keys = HashSet::new();
    for p in photos {
        if p.key.is_empty() || p.key.len() > 256 || p.key.chars().any(|c| c.is_control()) {
            return Err(StorageError::Invalid("照片标识非法".into()));
        }
        if !keys.insert(p.key) {
            return Err(StorageError::Invalid("照片标识重复".into()));
        }
        if p.bytes.len() as u64 > MAX_PHOTO_BYTES {
            return Err(StorageError::Invalid("单张照片大小超限".into()));
        }
    }
    Ok(())
}

fn ensure_sqlite_file(path: &Path) -> Result<(), StorageError> {
    let mut f = File::open(path)?;
    let mut header = [0u8; 16];
    f.read_exact(&mut header)
        .map_err(|_| StorageError::Invalid("源库不是有效 SQLite 文件".into()))?;
    if &header != b"SQLite format 3\0" {
        return Err(StorageError::Invalid("源库不是 SQLite 3 文件".into()));
    }
    Ok(())
}

fn path_str(p: &Path) -> Result<&str, StorageError> {
    p.to_str()
        .ok_or_else(|| StorageError::Invalid("路径包含非 UTF-8 字符".into()))
}

fn hash_file(path: &Path, limit: u64) -> Result<(u64, String), StorageError> {
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > limit {
            return Err(StorageError::Invalid("文件大小超限".into()));
        }
        hasher.update(&buf[..n]);
    }
    Ok((total, hex(&hasher.finalize())))
}

fn hash_bytes(bytes: &[u8]) -> (u64, String) {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    (bytes.len() as u64, hex(&hasher.finalize()))
}

fn hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0x0f) as usize] as char);
    }
    s
}

fn manifest_to_text(m: &PackageManifest) -> String {
    let mut s = String::new();
    s.push_str("rstar-backup\n");
    let _ = writeln!(s, "version={}", m.version);
    if m.version >= PACKAGE_VERSION_PLAIN {
        let _ = writeln!(s, "encryption=none");
    }
    let _ = writeln!(s, "created_ms={}", m.created_ms);
    let _ = writeln!(s, "db_entry={}", m.db_entry);
    let _ = writeln!(s, "db_size={}", m.db_size);
    let _ = writeln!(s, "db_sha256={}", m.db_sha256);
    let _ = writeln!(s, "photo_count={}", m.photos.len());
    for p in &m.photos {
        let _ = writeln!(s, "photo={}\t{}\t{}\t{}", p.entry, p.size, p.sha256, p.key);
    }
    s
}

fn parse_manifest(text: &str) -> Result<PackageManifest, StorageError> {
    let mut lines = text.split('\n');
    if lines.next() != Some("rstar-backup") {
        return Err(StorageError::Invalid("manifest 头无效".into()));
    }
    let mut version: Option<u32> = None;
    let mut encryption: Option<String> = None;
    let mut created_ms: Option<i64> = None;
    let mut db_entry: Option<String> = None;
    let mut db_size: Option<u64> = None;
    let mut db_sha256: Option<String> = None;
    let mut photo_count: Option<usize> = None;
    let mut photos = Vec::new();
    let mut seen_keys = HashSet::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        if line.contains('\r') {
            return Err(StorageError::Invalid("manifest 行尾非法".into()));
        }
        let (k, v) = line
            .split_once('=')
            .ok_or_else(|| StorageError::Invalid("manifest 行格式错误".into()))?;
        match k {
            "version" => {
                version = Some(
                    v.parse()
                        .map_err(|_| StorageError::Invalid("manifest version 非法".into()))?,
                )
            }
            "encryption" => encryption = Some(v.to_string()),
            "created_ms" => {
                created_ms = Some(
                    v.parse()
                        .map_err(|_| StorageError::Invalid("manifest created_ms 非法".into()))?,
                )
            }
            "db_entry" => db_entry = Some(v.to_string()),
            "db_size" => {
                db_size = Some(
                    v.parse()
                        .map_err(|_| StorageError::Invalid("manifest db_size 非法".into()))?,
                )
            }
            "db_sha256" => db_sha256 = Some(v.to_string()),
            "photo_count" => {
                photo_count = Some(
                    v.parse()
                        .map_err(|_| StorageError::Invalid("manifest photo_count 非法".into()))?,
                )
            }
            "photo" => {
                let mut it = v.splitn(4, '\t');
                let entry = it.next().unwrap_or_default();
                let size = it
                    .next()
                    .ok_or_else(|| StorageError::Invalid("photo 行缺大小".into()))?;
                let sha = it
                    .next()
                    .ok_or_else(|| StorageError::Invalid("photo 行缺哈希".into()))?;
                let key = it
                    .next()
                    .ok_or_else(|| StorageError::Invalid("photo 行缺标识".into()))?;
                if !valid_photo_entry(entry) {
                    return Err(StorageError::Invalid("photo 条目名非法".into()));
                }
                let size: u64 = size
                    .parse()
                    .map_err(|_| StorageError::Invalid("photo 大小非法".into()))?;
                if size > MAX_PHOTO_BYTES {
                    return Err(StorageError::Invalid("photo 大小超限".into()));
                }
                validate_hash(sha)?;
                if key.is_empty() || key.len() > 256 || key.chars().any(|c| c.is_control()) {
                    return Err(StorageError::Invalid("photo 标识非法".into()));
                }
                if !seen_keys.insert(key.to_string()) {
                    return Err(StorageError::Invalid("photo 标识重复".into()));
                }
                photos.push(PhotoEntry {
                    entry: entry.to_string(),
                    key: key.to_string(),
                    size,
                    sha256: sha.to_string(),
                });
            }
            _ => return Err(StorageError::Invalid(format!("manifest 未知键：{k}"))),
        }
    }
    let version = version.ok_or_else(|| StorageError::Invalid("manifest 缺 version".into()))?;
    let encrypted = match version {
        PACKAGE_VERSION => {
            if encryption.is_some() {
                return Err(StorageError::Invalid(
                    "v1 manifest 不接受 encryption 键".into(),
                ));
            }
            true
        }
        PACKAGE_VERSION_PLAIN => {
            if encryption.as_deref() != Some("none") {
                return Err(StorageError::Invalid(
                    "v2 manifest 必须声明 encryption=none".into(),
                ));
            }
            false
        }
        _ => {
            return Err(StorageError::Invalid(format!(
                "不支持的备份格式版本：{version}"
            )));
        }
    };
    let db_entry = db_entry.ok_or_else(|| StorageError::Invalid("manifest 缺 db_entry".into()))?;
    if db_entry != DB_ENTRY {
        return Err(StorageError::Invalid("db_entry 非法".into()));
    }
    let db_size = db_size.ok_or_else(|| StorageError::Invalid("manifest 缺 db_size".into()))?;
    if db_size == 0 || db_size > MAX_DB_BYTES {
        return Err(StorageError::Invalid("db_size 超限".into()));
    }
    let db_sha256 =
        db_sha256.ok_or_else(|| StorageError::Invalid("manifest 缺 db_sha256".into()))?;
    validate_hash(&db_sha256)?;
    let photo_count =
        photo_count.ok_or_else(|| StorageError::Invalid("manifest 缺 photo_count".into()))?;
    if photo_count != photos.len() || photo_count > MAX_PHOTOS {
        return Err(StorageError::Invalid("photo_count 与清单不一致".into()));
    }
    let total = photos
        .iter()
        .try_fold(db_size, |acc, p| acc.checked_add(p.size));
    if total.is_none_or(|t| t > MAX_TOTAL_BYTES) {
        return Err(StorageError::Invalid("包总大小超限".into()));
    }
    Ok(PackageManifest {
        version,
        created_ms: created_ms
            .ok_or_else(|| StorageError::Invalid("manifest 缺 created_ms".into()))?,
        db_entry,
        db_size,
        db_sha256,
        encrypted,
        photos,
    })
}

fn valid_photo_entry(name: &str) -> bool {
    let Some(rest) = name.strip_prefix("photos/") else {
        return false;
    };
    let Some(num) = rest.strip_suffix(".bin") else {
        return false;
    };
    num.len() == 8 && num.bytes().all(|b| b.is_ascii_digit())
}

fn validate_hash(sha: &str) -> Result<(), StorageError> {
    if sha.len() != 64
        || !sha
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err(StorageError::Invalid("SHA-256 格式非法".into()));
    }
    Ok(())
}

fn write_encrypted<W: Write + std::io::Seek>(
    writer: &mut ZipWriter<W>,
    name: &str,
    bytes: &[u8],
    password: &str,
) -> Result<(), StorageError> {
    let opts = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .with_aes_encryption(AesMode::Aes256, password);
    writer
        .start_file(name, opts)
        .map_err(|e| StorageError::Invalid(format!("写条目 {name} 失败: {e}")))?;
    writer.write_all(bytes)?;
    Ok(())
}

fn write_file_encrypted<W: Write + std::io::Seek>(
    writer: &mut ZipWriter<W>,
    name: &str,
    path: &Path,
    password: &str,
) -> Result<(), StorageError> {
    let opts = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .with_aes_encryption(AesMode::Aes256, password);
    writer
        .start_file(name, opts)
        .map_err(|e| StorageError::Invalid(format!("写条目 {name} 失败: {e}")))?;
    let mut src = File::open(path)?;
    std::io::copy(&mut src, writer)?;
    Ok(())
}

fn write_plain<W: Write + std::io::Seek>(
    writer: &mut ZipWriter<W>,
    name: &str,
    bytes: &[u8],
) -> Result<(), StorageError> {
    let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
    writer
        .start_file(name, opts)
        .map_err(|e| StorageError::Invalid(format!("写条目 {name} 失败: {e}")))?;
    writer.write_all(bytes)?;
    Ok(())
}

fn write_file_plain<W: Write + std::io::Seek>(
    writer: &mut ZipWriter<W>,
    name: &str,
    path: &Path,
) -> Result<(), StorageError> {
    let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
    writer
        .start_file(name, opts)
        .map_err(|e| StorageError::Invalid(format!("写条目 {name} 失败: {e}")))?;
    let mut f = File::open(path)?;
    std::io::copy(&mut f, writer)?;
    Ok(())
}

fn find_entry<R: Read + std::io::Seek>(
    zip: &ZipArchive<R>,
    name: &str,
) -> Result<usize, StorageError> {
    (0..zip.len())
        .find(|&i| zip.name_for_index(i) == Some(name))
        .ok_or_else(|| StorageError::Invalid(format!("缺少条目：{name}")))
}

/// 条目加密模式；非 AES 的加密（ZipCrypto）拒绝。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EntryMode {
    Plain,
    Aes256,
}

fn entry_mode<R: Read + std::io::Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
) -> Result<EntryMode, StorageError> {
    let encrypted = {
        let entry = zip
            .by_index_raw(idx)
            .map_err(|e| StorageError::Invalid(format!("读取条目失败: {e}")))?;
        entry.encrypted()
    };
    if !encrypted {
        return Ok(EntryMode::Plain);
    }
    let info = zip
        .get_aes_verification_key_and_salt(idx)
        .map_err(|e| StorageError::Invalid(format!("读取加密信息失败: {e}")))?;
    match info {
        Some(i) if i.aes_mode == AesMode::Aes256 => Ok(EntryMode::Aes256),
        Some(_) => Err(StorageError::Invalid("条目不是 AES-256".into())),
        None => Err(StorageError::Invalid("条目加密方式不受支持".into())),
    }
}

fn read_entry_to_string<R: Read + std::io::Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
    password: &[u8],
    limit: u64,
) -> Result<String, StorageError> {
    let mut entry = zip
        .by_index_decrypt(idx, password)
        .map_err(|e| StorageError::Invalid(format!("解密失败（口令错误或包损坏）: {e}")))?;
    let mut out = Vec::new();
    let n = entry
        .by_ref()
        .take(limit + 1)
        .read_to_end(&mut out)
        .map_err(|e| StorageError::Invalid(format!("读取 manifest 失败: {e}")))?;
    if n as u64 > limit {
        return Err(StorageError::Invalid("manifest 超限".into()));
    }
    String::from_utf8(out).map_err(|_| StorageError::Invalid("manifest 不是 UTF-8".into()))
}

fn hash_zip_entry<R: Read + std::io::Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
    password: &[u8],
    expected_size: u64,
) -> Result<(u64, String), StorageError> {
    let mut entry = zip
        .by_index_decrypt(idx, password)
        .map_err(|e| StorageError::Invalid(format!("解密失败（口令错误或包损坏）: {e}")))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = entry.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > expected_size || total > MAX_TOTAL_BYTES {
            return Err(StorageError::Invalid("条目展开大小与 manifest 不符".into()));
        }
        hasher.update(&buf[..n]);
    }
    Ok((total, hex(&hasher.finalize())))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::migrate;

    fn temp_dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!(
            "rstar-b1-{tag}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn synthetic_db(path: &Path) {
        let conn = Connection::open(path).unwrap();
        migrate::migrate(&conn).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, '合成账本')", [])
            .unwrap();
        conn.execute_batch(
            "INSERT INTO configs(key, value) VALUES ('alipan_token', 'SECRET-TOKEN-XYZ');
             INSERT INTO configs(key, value) VALUES ('alipan_refresh', 'SECRET-REFRESH');
             INSERT INTO configs(key, value) VALUES ('month_start', '1');
             INSERT INTO configs(key, value) VALUES ('theme_mode', 'dark');
             INSERT INTO accounts(id, book_id, name, opening_balance_cents, balance_cents)
                 VALUES (1, 1, '合成现金', 10000, 8800);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 1, 0, 1000, 1200, 1);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id, deleted)
                 VALUES (2, 1, 0, 2000, 999, 1, 1);",
        )
        .unwrap();
    }

    fn admin_photos() -> Vec<PhotoInput<'static>> {
        static A: &[u8] = b"\x89PNG\r\n\x1a\nsynthetic-photo-A";
        static B: &[u8] = b"\xff\xd8\xff\xe0synthetic-photo-B";
        vec![
            PhotoInput {
                key: "2026/11/receipt-a.png",
                bytes: A,
            },
            PhotoInput {
                key: "2026/11/receipt-b.jpg",
                bytes: B,
            },
        ]
    }

    fn read_zip_entry(path: &Path, name: &str, password: &str) -> Result<Vec<u8>, StorageError> {
        let file = File::open(path)?;
        let mut zip = ZipArchive::new(BufReader::new(file))
            .map_err(|e| StorageError::Invalid(format!("ZIP: {e}")))?;
        let idx = find_entry(&zip, name)?;
        let mut entry = zip
            .by_index_decrypt(idx, password.as_bytes())
            .map_err(|e| StorageError::Invalid(format!("解密: {e}")))?;
        let mut out = Vec::new();
        entry.read_to_end(&mut out)?;
        Ok(out)
    }

    #[test]
    fn roundtrip_strips_credentials_and_verifies_entries() {
        let dir = temp_dir("roundtrip");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let photos = admin_photos();
        let out = dir.join("backup.rstar");
        let written = write_package(
            &db,
            &photos,
            &out,
            Some("correct horse battery"),
            1_700_000_000_000,
        )
        .unwrap();
        assert_eq!(written.manifest.version, PACKAGE_VERSION);
        assert_eq!(written.manifest.photos.len(), 2);

        // 每个条目都是 AES-256 加密，且同内容两次输出不同（新盐）
        let raw = fs::read(&out).unwrap();
        let mut zip = ZipArchive::new(std::io::Cursor::new(raw.clone())).unwrap();
        assert_eq!(zip.len(), 4);
        for i in 0..zip.len() {
            let info = zip.get_aes_verification_key_and_salt(i).unwrap().unwrap();
            assert_eq!(info.aes_mode, AesMode::Aes256);
            assert!(zip.by_index_raw(i).unwrap().encrypted());
        }
        drop(zip);
        let out2 = dir.join("backup2.rstar");
        write_package(
            &db,
            &photos,
            &out2,
            Some("correct horse battery"),
            1_700_000_000_000,
        )
        .unwrap();
        assert_ne!(fs::read(&out).unwrap(), fs::read(&out2).unwrap());

        // 验证 + 提取 DB；凭据被剔除，普通配置保留
        let manifest = verify_package(&out, Some("correct horse battery")).unwrap();
        assert_eq!(manifest, written.manifest);
        let extracted = dir.join("extracted.db");
        extract_database(&out, Some("correct horse battery"), &extracted).unwrap();
        let conn = Connection::open(&extracted).unwrap();
        let alipan: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM configs WHERE substr(key, 1, 7) = 'alipan_'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(alipan, 0);
        let month: String = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'month_start'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(month, "1");
        let integrity: String = conn
            .query_row("PRAGMA integrity_check", [], |r| r.get(0))
            .unwrap();
        assert_eq!(integrity, "ok");
        let (rows, deleted, balance): (i64, i64, i64) = conn
            .query_row(
                "SELECT (SELECT COUNT(*) FROM details),
                        (SELECT COALESCE(SUM(deleted), 0) FROM details),
                        (SELECT balance_cents FROM accounts WHERE id = 1)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(
            (rows, deleted, balance),
            (2, 1, 8_800),
            "明细/软删/余额保留"
        );

        // 明文包字节里不出现凭据值/前缀（条目名只有受控名）
        let hay = String::from_utf8_lossy(&raw);
        assert!(!hay.contains("SECRET-TOKEN-XYZ"));
        assert!(!hay.contains("alipan_token"));
        let manifest_bytes = read_zip_entry(&out, MANIFEST_ENTRY, "correct horse battery").unwrap();
        let manifest_text = String::from_utf8_lossy(&manifest_bytes);
        assert!(!manifest_text.contains("SECRET"));
        assert!(!manifest_text.contains("alipan_"));
        let _ = fs::remove_dir_all(dir);
    }

    /// 100 张合成图（含相同内容的两个不同标识）+ 源库字节不变 + 图片清单完整。
    #[test]
    fn hundred_photos_keep_source_untouched() {
        let dir = temp_dir("photos");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let before = fs::read(&db).unwrap();
        let keys: Vec<String> = (0..100).map(|i| format!("dir/{i}.bin")).collect();
        let bytes_a = vec![7u8; 300];
        let bytes_b = vec![8u8; 300];
        let mut inputs: Vec<PhotoInput<'_>> = Vec::new();
        for (i, key) in keys.iter().enumerate() {
            let bytes: &[u8] = match i {
                50 | 51 => &bytes_a,
                52 => &bytes_b,
                _ => b"photo",
            };
            inputs.push(PhotoInput { key, bytes });
        }
        let out = dir.join("many.rstar");
        let written = write_package(&db, &inputs, &out, Some("correct horse battery"), 42).unwrap();
        assert_eq!(written.manifest.photos.len(), 100);
        assert_eq!(
            written.manifest.photos[50].sha256,
            written.manifest.photos[51].sha256
        );
        assert_ne!(
            written.manifest.photos[50].sha256,
            written.manifest.photos[52].sha256
        );
        assert_eq!(fs::read(&db).unwrap(), before, "源库字节不得改变");

        let manifest = verify_package(&out, Some("correct horse battery")).unwrap();
        assert_eq!(manifest.photos.len(), 100);
        // 条目名受控，不含原标识
        assert!(manifest.photos.iter().all(|p| valid_photo_entry(&p.entry)));
        assert!(!manifest.photos.iter().any(|p| p.entry.contains("dir/")));
        let _ = fs::remove_dir_all(dir);
    }

    /// 未知/越界条目必须拒绝（路径逃逸由受控名白名单保证）。
    #[test]
    fn rejects_unknown_and_traversal_entries() {
        let dir = temp_dir("traversal");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let (size, sha) = hash_file(&db, MAX_DB_BYTES).unwrap();
        let manifest = PackageManifest {
            version: PACKAGE_VERSION,
            created_ms: 1,
            db_entry: DB_ENTRY.to_string(),
            db_size: size,
            db_sha256: sha,
            encrypted: true,
            photos: Vec::new(),
        };
        let out = dir.join("evil.rstar");
        {
            let f = File::create(&out).unwrap();
            let mut w = ZipWriter::new(BufWriter::new(f));
            let opts = SimpleFileOptions::default()
                .compression_method(CompressionMethod::Deflated)
                .with_aes_encryption(AesMode::Aes256, "correct horse battery");
            w.start_file(MANIFEST_ENTRY, opts).unwrap();
            w.write_all(manifest_to_text(&manifest).as_bytes()).unwrap();
            w.start_file(DB_ENTRY, opts).unwrap();
            let mut src = File::open(&db).unwrap();
            std::io::copy(&mut src, &mut w).unwrap();
            w.start_file("../evil.txt", opts).unwrap();
            w.write_all(b"escape").unwrap();
            w.finish().unwrap();
        }
        let err = verify_package(&out, Some("correct horse battery")).unwrap_err();
        assert!(format!("{err}").contains("未知条目"), "{err}");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn wrong_password_and_tamper_fail() {
        let dir = temp_dir("reject");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let out = dir.join("backup.rstar");
        write_package(&db, &[], &out, Some("correct horse battery"), 1).unwrap();
        assert!(verify_package(&out, Some("wrong password!")).is_err());

        // 截断：必须失败且不产出 DB
        let mut bytes = fs::read(&out).unwrap();
        bytes.truncate(bytes.len() / 2);
        let broken = dir.join("broken.rstar");
        fs::write(&broken, &bytes).unwrap();
        assert!(verify_package(&broken, Some("correct horse battery")).is_err());
        assert!(
            extract_database(&broken, Some("correct horse battery"), &dir.join("x.db")).is_err()
        );
        assert!(!dir.join("x.db").exists());

        // 换掉 DB 内容（manifest 不变）：哈希不符
        let alt = dir.join("alternate.rstar");
        {
            let f = File::create(&alt).unwrap();
            let mut w = ZipWriter::new(BufWriter::new(f));
            let opts = SimpleFileOptions::default()
                .compression_method(CompressionMethod::Deflated)
                .with_aes_encryption(AesMode::Aes256, "correct horse battery");
            w.start_file(MANIFEST_ENTRY, opts).unwrap();
            let m = parse_manifest(&{
                let z = File::open(&out).unwrap();
                let mut a = ZipArchive::new(BufReader::new(z)).unwrap();
                let idx = find_entry(&a, MANIFEST_ENTRY).unwrap();
                read_entry_to_string(
                    &mut a,
                    idx,
                    "correct horse battery".as_bytes(),
                    MAX_MANIFEST_BYTES,
                )
                .unwrap()
            })
            .unwrap();
            w.write_all(manifest_to_text(&m).as_bytes()).unwrap();
            w.start_file(DB_ENTRY, opts).unwrap();
            w.write_all(b"not the original database").unwrap();
            w.finish().unwrap();
        }
        assert!(verify_package(&alt, Some("correct horse battery")).is_err());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn plaintext_v2_roundtrip_keeps_photo_keys_and_needs_no_password() {
        let dir = temp_dir("plain");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let photos = [PhotoInput {
            key: "book_1/receipt.png",
            bytes: b"plain-photo",
        }];
        let out = dir.join("plain.rstar");
        let written = write_package(&db, &photos, &out, None, 1_700_000_000_000).unwrap();
        assert_eq!(written.manifest.version, PACKAGE_VERSION_PLAIN);
        assert!(!written.manifest.encrypted);
        assert!(!package_is_encrypted(&out).unwrap());

        // v2 条目均为明文；manifest 显式写 encryption=none
        let raw = fs::read(&out).unwrap();
        let mut zip = ZipArchive::new(std::io::Cursor::new(raw)).unwrap();
        for i in 0..zip.len() {
            assert!(!zip.by_index_raw(i).unwrap().encrypted());
        }
        drop(zip);

        let manifest = verify_package(&out, None).unwrap();
        assert_eq!(manifest, written.manifest);
        let photo_dir = dir.join("photos");
        let extracted = extract_photos(&out, None, &photo_dir).unwrap();
        assert_eq!(extracted.len(), 1);
        assert_eq!(
            fs::read(photo_dir.join("book_1/receipt.png")).unwrap(),
            b"plain-photo"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn encrypted_v1_requires_password_and_reports_encrypted() {
        let dir = temp_dir("encmeta");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let out = dir.join("enc.rstar");
        let written = write_package(&db, &[], &out, Some("correct horse battery"), 1).unwrap();
        assert!(written.manifest.encrypted);
        assert!(package_is_encrypted(&out).unwrap());
        assert!(verify_package(&out, None).is_err());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn rejects_bad_inputs() {
        let dir = temp_dir("bad");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let out = dir.join("backup.rstar");
        // 弱口令
        assert!(write_package(&db, &[], &out, Some("short"), 1).is_err());
        // 重复照片标识
        let a = PhotoInput {
            key: "same",
            bytes: b"a",
        };
        assert!(write_package(&db, &[a, a], &out, Some("correct horse battery"), 1).is_err());
        // 控制字符
        let ctrl = PhotoInput {
            key: "bad\nkey",
            bytes: b"a",
        };
        assert!(write_package(&db, &[ctrl], &out, Some("correct horse battery"), 1).is_err());
        // 非 SQLite
        let fake = dir.join("fake.db");
        fs::write(&fake, b"not sqlite").unwrap();
        assert!(write_package(&fake, &[], &out, Some("correct horse battery"), 1).is_err());
        let _ = fs::remove_dir_all(dir);
    }
}
