//! B1：便携备份容器 `.rstar`（WinZip AES-256 ZIP）。
//!
//! 格式（ADR-0039 批准记录 / `02-backup-restore.md` B1）：
//! - 标准 WinZip AES-256（AE-2）ZIP，不是 ZipCrypto、普通 ZIP 或自定义字节串；
//! - 每个条目独立随机盐/认证码；条目名在中央目录可见（只放受控名）；
//! - 条目固定为 `db.sqlite`、`photos/NNNNNNNN.bin`、受管规则与末尾 `manifest.json`；
//! - manifest 自身也加密，记录版本、创建时间、DB/照片的字节数与 SHA-256；
//! - 写包前先把源库 `VACUUM INTO` 私有副本，按共享排除清单删除本机凭据/隐私/
//!   运行态配置，再 `VACUUM INTO` 干净文件；
//! - 照片/规则输入为磁盘路径，数据以 64 KiB 缓冲流式写入并同步算 SHA-256；
//! - 读包按中央目录条目名定位 manifest（兼容旧包 `manifest.txt` 与前置布局）。
//!
//! 本模块只做容器读写与验证，不接恢复按钮、不改主库（B2 再接）。
//! 所有错误信息只含条目名/校验类别，不含业务内容或口令。

use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Write};
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};
use zip::write::FileOptions;
#[cfg(test)]
use zip::write::SimpleFileOptions;
use zip::{AesMode, CompressionMethod, ZipArchive, ZipWriter};

use crate::StorageError;

/// 容器版本（与 DB schema 版本独立）。
pub const PACKAGE_VERSION: u32 = 1;
/// 明文容器版本（ADR-0050：v2 显式标记 `encryption=none`）。
pub const PACKAGE_VERSION_PLAIN: u32 = 2;
/// ADR-0082：加密规则容器版本（AES-256，manifest 无 `encryption` 键）。
pub const PACKAGE_VERSION_RULES: u32 = 3;
/// ADR-0082：明文规则容器版本（manifest 必填 `encryption=none`）。
pub const PACKAGE_VERSION_RULES_PLAIN: u32 = 4;
/// 新包 manifest 条目名（最后写入，按中央目录条目名定位）。
pub const MANIFEST_ENTRY: &str = "manifest.json";
/// 旧包 manifest 条目名（只读兼容，允许位于任意条目序号）。
pub const LEGACY_MANIFEST_ENTRY: &str = "manifest.txt";
/// DB 条目名。
pub const DB_ENTRY: &str = "db.sqlite";
/// 用户覆盖文件条目名（fixed）。
pub const RULE_OVERRIDE_ENTRY: &str = "rules/auto_overrides.ini";
/// 订阅条目目录前缀。
pub const RULE_SUBSCRIPTIONS_PREFIX: &str = "rules/subscriptions/";
/// manifest 最大字节数（含 20,000 张照片键的文本清单仍须留余量）。
pub const MAX_MANIFEST_BYTES: u64 = 8 << 20;
/// DB 最大字节数（与 B1 的展开上限一致；超出拒绝）。
pub const MAX_DB_BYTES: u64 = 512 << 20;
/// 单张照片最大字节数。
pub const MAX_PHOTO_BYTES: u64 = 64 << 20;
/// 照片数量上限。
pub const MAX_PHOTOS: usize = 20_000;
/// ZIP 条目数量上限（manifest + DB + 照片 + override + 订阅，留规则/未来余量）。
pub const MAX_PACKAGE_ENTRIES: usize = 20_200;
/// 压缩比检查的最小解压体积；小条目压缩比无统计意义。
pub const RATIO_CHECK_MIN_BYTES: u64 = 64 * 1024;
/// 解压后超过 `RATIO_CHECK_MIN_BYTES` 的条目允许的最大压缩比。
pub const MAX_COMPRESSION_RATIO: u64 = 100;
/// 口令最短长度（字符数；B1 要求强口令，UI 还要二次确认）。
pub const MIN_PASSWORD_CHARS: usize = 8;
/// `auto_overrides.ini` 大小上限（ADR-0082）。
pub const MAX_RULE_OVERRIDE_BYTES: u64 = 256 * 1024;
/// 单个订阅 wrapper 文件大小上限（ADR-0082）。
pub const MAX_RULE_SUB_BYTES: u64 = 2 * 1024 * 1024;
/// 订阅数量上限（enabled + disabled 总数，ADR-0082）。
pub const MAX_RULE_SUBSCRIPTIONS: usize = 64;
/// 受管规则总字节上限（override + 全部订阅，ADR-0082）。
pub const MAX_RULES_TOTAL_BYTES: u64 = 16 * 1024 * 1024;
/// 稳定错误码：照片数量超限。
pub const ERR_TOO_MANY_PHOTOS: &str = "backup_too_many_photos";
/// 稳定错误码：ZIP 条目数量超限。
pub const ERR_TOO_MANY_ENTRIES: &str = "backup_package_too_many_entries";
/// 稳定错误码：单张照片超过上限。
pub const ERR_PHOTO_TOO_LARGE: &str = "backup_photo_too_large";
/// 稳定错误码：DB 超过上限。
pub const ERR_DB_TOO_LARGE: &str = "backup_db_too_large";
/// 稳定错误码：manifest 超过上限。
pub const ERR_MANIFEST_TOO_LARGE: &str = "backup_manifest_too_large";
/// 稳定错误码：条目解压大小与 manifest 不符或异常压缩比。
pub const ERR_COMPRESSION_RATIO: &str = "backup_compression_ratio";
/// 稳定错误码：包体积/汇总值溢出。
pub const ERR_PACKAGE_OVERFLOW: &str = "backup_package_overflow";
/// 写前磁盘空间估算额外预留（临时文件/文件系统波动/解包余量）。
pub const FREE_SPACE_MARGIN_BYTES: u64 = 64 << 20;

/// 写入包时的一张照片：`key` 是调用方的逻辑标识（可含路径/业务名），只写入
/// **加密的 manifest**；ZIP 条目名固定为 `photos/NNNNNNNN.bin`。`path` 指向
/// 磁盘上的原始文件，写包时流式读取，不整体载入内存。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoInput {
    /// 逻辑标识（同一包内唯一；不得含控制字符）
    pub key: String,
    /// 原始文件路径（本模块不校验图片格式，只校验大小/哈希）
    pub path: PathBuf,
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

/// 写入包时的一个受管订阅文件：`file_name` 必须是 `<64hex>.json`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleSubscriptionInput {
    /// 订阅 wrapper 文件名（`<64 位小写 hex>.json`）
    pub file_name: String,
    /// wrapper 原始文件路径（原样流式写入，不重写 JSON）
    pub path: PathBuf,
}

/// 写入包时的受管规则输入（ADR-0082）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RuleInput {
    /// `auto_overrides.ini` 原始文件路径；不存在为 None
    pub override_path: Option<PathBuf>,
    /// 受管订阅 wrapper 原始文件列表
    pub subscriptions: Vec<RuleSubscriptionInput>,
}

impl RuleInput {
    /// 空规则集合（旧 v1/v2 调用或测试用）。
    pub fn empty() -> Self {
        RuleInput {
            override_path: None,
            subscriptions: Vec::new(),
        }
    }
}

/// 写前空间估算：只校验路径元数据与域上限，不读文件内容、不创建任何文件。
///
/// 超限返回与 [`write_package`] 相同的稳定错误码（`backup_db_too_large`、
/// `backup_photo_too_large`、`backup_too_many_photos`、`rules_backup_*` 等）。
pub fn estimate_package_size(
    db_bytes: u64,
    photos: &[PhotoInput],
    rules: &RuleInput,
) -> Result<PackageSizeEstimate, StorageError> {
    validate_db_size(db_bytes)?;
    let photo_sizes = validate_photos(photos)?;
    let validated_rules = validate_rule_inputs(rules)?;
    let overflow = || StorageError::Invalid(format!("{ERR_PACKAGE_OVERFLOW}: 空间估算溢出"));
    let photo_bytes = photo_sizes
        .iter()
        .try_fold(0u64, |acc, size| acc.checked_add(*size))
        .ok_or_else(overflow)?;
    let mut rules_bytes = validated_rules
        .override_file
        .as_ref()
        .map(|(_, _, size)| *size)
        .unwrap_or(0);
    for (_, _, size) in &validated_rules.subscriptions {
        rules_bytes = rules_bytes.checked_add(*size).ok_or_else(overflow)?;
    }
    let raw_bytes = db_bytes
        .checked_add(photo_bytes)
        .and_then(|v| v.checked_add(rules_bytes))
        .ok_or_else(overflow)?;
    let rule_entries =
        usize::from(validated_rules.override_file.is_some()) + validated_rules.subscriptions.len();
    let entry_count = 2usize
        .checked_add(photos.len())
        .and_then(|v| v.checked_add(rule_entries))
        .ok_or_else(overflow)?;
    let entry_count_u64 = u64::try_from(entry_count).map_err(|_| overflow())?;
    let photo_count_u64 = u64::try_from(photos.len()).map_err(|_| overflow())?;
    let rule_count_u64 = u64::try_from(rule_entries).map_err(|_| overflow())?;
    let manifest_estimate = 2048u64
        .checked_add(photo_count_u64.checked_mul(400).ok_or_else(overflow)?)
        .and_then(|v| v.checked_add(rule_count_u64.checked_mul(256)?))
        .ok_or_else(overflow)?;
    let zip_overhead = entry_count_u64.checked_mul(512).ok_or_else(overflow)?;
    let estimated_package_bytes = raw_bytes
        .checked_add(zip_overhead)
        .and_then(|v| v.checked_add(manifest_estimate))
        .ok_or_else(overflow)?;
    let scratch_bytes = db_bytes.checked_mul(2).ok_or_else(overflow)?;
    let required_free_bytes = estimated_package_bytes
        .checked_add(scratch_bytes)
        .and_then(|v| v.checked_add(FREE_SPACE_MARGIN_BYTES))
        .ok_or_else(overflow)?;
    Ok(PackageSizeEstimate {
        db_bytes,
        photo_bytes,
        rules_bytes,
        photo_count: photos.len(),
        estimated_package_bytes,
        scratch_bytes,
        required_free_bytes,
    })
}

/// manifest 中的一条规则条目（override 或订阅）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleFileEntry {
    /// 受控 ZIP 条目名（`rules/auto_overrides.ini` 或 `rules/subscriptions/<64hex>.json`）
    pub entry: String,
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
    /// 是否 AES-256 加密（v1/v3 恒 true；v2/v4 `encryption=none` 为 false）
    pub encrypted: bool,
    /// 照片清单
    pub photos: Vec<PhotoEntry>,
    /// 受管 override 条目（仅 v3/v4 且 present=1 时 Some）
    pub rule_override: Option<RuleFileEntry>,
    /// 受管订阅条目（仅 v3/v4；空表示备份时点无订阅）
    pub rule_subscriptions: Vec<RuleFileEntry>,
}

impl PackageManifest {
    /// 是否为 v3/v4（携带受管规则段的格式）。
    pub fn has_rules_section(&self) -> bool {
        is_rules_version(self.version)
    }

    /// `rule_override_present` 语义值。
    pub fn rule_override_present(&self) -> bool {
        self.rule_override.is_some()
    }

    /// 订阅条目数量。
    pub fn rule_subscription_count(&self) -> usize {
        self.rule_subscriptions.len()
    }
}

/// 是否为携带受管规则段的版本（v3/v4）。
pub const fn is_rules_version(version: u32) -> bool {
    matches!(version, PACKAGE_VERSION_RULES | PACKAGE_VERSION_RULES_PLAIN)
}

/// 订阅文件名是否为 `<64 位小写 hex>.json`。
pub fn is_valid_subscription_file_name(name: &str) -> bool {
    let Some(stem) = name.strip_suffix(".json") else {
        return false;
    };
    stem.len() == 64
        && stem
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// 校验受管订阅条目名；合法返回文件名。
pub fn subscription_file_name(entry: &str) -> Option<&str> {
    let name = entry.strip_prefix(RULE_SUBSCRIPTIONS_PREFIX)?;
    if name.contains('/') || name.contains('\\') || !is_valid_subscription_file_name(name) {
        return None;
    }
    Some(name)
}

fn rules_err(code: &str, msg: impl AsRef<str>) -> StorageError {
    StorageError::Invalid(format!("{code}: {}", msg.as_ref()))
}

/// 写包结果：清单 + 输出路径。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WrittenPackage {
    /// 输出文件
    pub path: PathBuf,
    /// 清单
    pub manifest: PackageManifest,
}

/// 写前 `.rstar` 空间估算（只读路径元数据，不读文件内容）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackageSizeEstimate {
    /// 源 DB 字节数
    pub db_bytes: u64,
    /// 将入包照片字节数
    pub photo_bytes: u64,
    /// 将入包规则字节数
    pub rules_bytes: u64,
    /// 将入包照片数
    pub photo_count: usize,
    /// 包文件保守估算（未压缩源数据 + ZIP 条目开销 + manifest 估算）
    pub estimated_package_bytes: u64,
    /// 同目录临时副本峰值（两份 DB 清洗副本）
    pub scratch_bytes: u64,
    /// 建议可用空间下限（包估算 + 临时副本 + 64 MiB 余量）
    pub required_free_bytes: u64,
}

/// 临时目录守卫：成功/失败都清理（不清理用户源文件）。
pub(crate) struct Scratch(pub(crate) PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub(crate) fn scratch_dir(near: &Path) -> Result<Scratch, StorageError> {
    let parent = near.parent().unwrap_or_else(|| Path::new("."));
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = parent.join(format!(".rstar-work-{}-{nanos}", std::process::id()));
    fs::create_dir_all(&dir)?;
    Ok(Scratch(dir))
}

/// 以「独占占位 + 同目录 rename」发布新文件，不依赖硬链接。
///
/// Android 外部存储（FUSE 模拟存储）通常不支持 `link(2)`，硬链接发布会 EPERM。
/// 这里先用 `create_new` 在目标路径独占创建空占位：目标已存在或并发同名备份
/// 只有一方能拿到占位，另一方立即得到「目标备份文件已存在」且不改动既有文件；
/// 随后同目录 rename 原子替换自己刚创建的占位。rename 失败时删除占位，不留空
/// 文件，临时目录由 [`Scratch`] 统一清理。进程若恰在占位后、rename 前被杀，
/// 最坏留下一个 0 字节同名文件，后续备份按撞名规则改用 `-1` 后缀而不会覆盖。
pub(crate) fn publish_new_file(tmp: &Path, out: &Path) -> Result<(), StorageError> {
    match fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(out)
    {
        Ok(file) => drop(file),
        Err(e) => {
            return Err(
                if e.kind() == std::io::ErrorKind::AlreadyExists
                    || fs::symlink_metadata(out).is_ok()
                {
                    StorageError::Invalid("目标备份文件已存在".into())
                } else {
                    StorageError::Io(e)
                },
            );
        }
    }
    if let Err(e) = fs::rename(tmp, out) {
        let _ = fs::remove_file(out);
        return Err(StorageError::Io(e));
    }
    Ok(())
}

/// 生成便携包。`source_db` 只读打开，所有清洗都在临时副本上完成。
///
/// 按 `password` 选择版本：`Some` → v3（AES-256），`None` → v4（明文）；
/// 不再生成 v1/v2。DB、照片与规则均从磁盘路径以 64 KiB 缓冲流式写入，
/// 边写边算大小与 SHA-256；`manifest.json` 最后写入。
/// `out` 必须位于可写目录；写入先落同目录临时文件，sync 后以「create_new 占位 +
/// 同目录 rename」不覆盖落盘（不依赖硬链接），发布后对父目录做 best-effort fsync。
pub fn write_package(
    source_db: &Path,
    photos: &[PhotoInput],
    rules: &RuleInput,
    out: &Path,
    password: Option<&str>,
    created_ms: i64,
) -> Result<WrittenPackage, StorageError> {
    if let Some(password) = password {
        validate_password(password)?;
    }
    if fs::symlink_metadata(out).is_ok() {
        return Err(StorageError::Invalid("目标备份文件已存在".into()));
    }
    let photo_sizes = validate_photos(photos)?;
    let validated_rules = validate_rule_inputs(rules)?;
    ensure_sqlite_file(source_db)?;

    let scratch = scratch_dir(out)?;
    let raw_copy = scratch.0.join("raw.db");
    let clean_copy = scratch.0.join("clean.db");

    // 1) 一致性快照（只读源库 + VACUUM INTO 私有副本）
    {
        let src = Connection::open_with_flags(source_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        src.execute("VACUUM INTO ?1", [path_str(&raw_copy)?])?;
    }
    // 2) 按共享排除清单剔除凭据/隐私/运行态，再 VACUUM 成干净文件
    {
        let conn = Connection::open(&raw_copy)?;
        crate::backup::strip_excluded_configs(&conn)?;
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
    let clean_size = fs::symlink_metadata(&clean_copy)?.len();
    validate_db_size(clean_size)?;

    // 3) 流式写 ZIP：DB → 照片 → 规则 → manifest.json（最后）。加密与明文互斥。
    let tmp_out = scratch.0.join("package.rstar");
    let (manifest, _manifest_size) = {
        let f = File::create(&tmp_out)?;
        let mut writer = ZipWriter::new(BufWriter::new(f));
        let (db_size, db_sha256) = write_file_entry(
            &mut writer,
            DB_ENTRY,
            &clean_copy,
            password,
            clean_size,
            MAX_DB_BYTES,
        )?;
        let mut photo_entries = Vec::with_capacity(photos.len());
        for (i, (photo, expected_size)) in photos.iter().zip(photo_sizes).enumerate() {
            let entry_name = format!("photos/{i:08}.bin");
            let (size, sha256) = write_file_entry(
                &mut writer,
                &entry_name,
                &photo.path,
                password,
                expected_size,
                MAX_PHOTO_BYTES,
            )?;
            photo_entries.push(PhotoEntry {
                entry: entry_name,
                key: photo.key.clone(),
                size,
                sha256,
            });
        }
        let rule_override = match validated_rules.override_file {
            Some((entry, path, expected_size)) => {
                let (size, sha256) = write_file_entry(
                    &mut writer,
                    entry,
                    path,
                    password,
                    expected_size,
                    MAX_RULE_OVERRIDE_BYTES,
                )?;
                Some(RuleFileEntry {
                    entry: entry.to_string(),
                    size,
                    sha256,
                })
            }
            None => None,
        };
        let mut rule_subscriptions = Vec::with_capacity(validated_rules.subscriptions.len());
        for (entry, path, expected_size) in &validated_rules.subscriptions {
            let (size, sha256) = write_file_entry(
                &mut writer,
                entry,
                path,
                password,
                *expected_size,
                MAX_RULE_SUB_BYTES,
            )?;
            rule_subscriptions.push(RuleFileEntry {
                entry: entry.clone(),
                size,
                sha256,
            });
        }
        let encrypted = password.is_some();
        let manifest = PackageManifest {
            version: if encrypted {
                PACKAGE_VERSION_RULES
            } else {
                PACKAGE_VERSION_RULES_PLAIN
            },
            created_ms,
            db_entry: DB_ENTRY.to_string(),
            db_size,
            db_sha256,
            encrypted,
            photos: photo_entries,
            rule_override,
            rule_subscriptions,
        };
        let manifest_text = manifest_to_text(&manifest);
        if manifest_text.len() as u64 > MAX_MANIFEST_BYTES {
            return Err(StorageError::Invalid(format!(
                "{ERR_MANIFEST_TOO_LARGE}: manifest 大小超限"
            )));
        }
        let manifest_size = write_bytes_entry(
            &mut writer,
            MANIFEST_ENTRY,
            manifest_text.as_bytes(),
            password,
        )?;
        let mut buf = writer
            .finish()
            .map_err(|e| StorageError::Invalid(format!("ZIP 收尾失败: {e}")))?;
        buf.flush()?;
        // Windows 上对只读句柄 FlushFileBuffers 会拒绝；这里用写句柄。
        buf.get_ref().sync_all()?;
        (manifest, manifest_size)
    };
    // 读包按同一阈值拒绝异常压缩比；写后自检避免产出自身无法恢复的包。
    {
        let check = File::open(&tmp_out)?;
        let mut zip = ZipArchive::new(BufReader::new(check))
            .map_err(|e| StorageError::Invalid(format!("ZIP 自检失败: {e}")))?;
        for i in 0..zip.len() {
            let name = zip.name_for_index(i).unwrap_or_default().to_string();
            let (declared, compressed) = entry_sizes(&mut zip, i)?;
            check_compression_ratio(declared, compressed, &name)?;
        }
    }
    publish_new_file(&tmp_out, out)?;
    // rename 已让新文件原子可见且数据此前已 sync_all；父目录 fsync 只影响断电后
    // 目录项持久性，部分文件系统（如 Android FUSE）不支持，失败按 best-effort 忽略。
    let parent = out
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    sync_dir(parent);
    Ok(WrittenPackage {
        path: out.to_path_buf(),
        manifest,
    })
}

/// 校验写入的受管规则输入并返回排序后的条目、路径与大小。
pub(crate) struct ValidatedRuleInputs<'a> {
    pub(crate) override_file: Option<(&'static str, &'a Path, u64)>,
    pub(crate) subscriptions: Vec<(String, &'a Path, u64)>,
}

fn validate_managed_file(path: &Path, limit: u64) -> Result<u64, StorageError> {
    let meta = fs::symlink_metadata(path)
        .map_err(|_| rules_err("rules_backup_entry_invalid", "受管规则文件不存在或不可读"))?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(rules_err(
            "rules_backup_entry_invalid",
            "受管规则路径不是普通文件",
        ));
    }
    if meta.len() > limit {
        return Err(rules_err("rules_backup_too_large", "规则文件大小超限"));
    }
    Ok(meta.len())
}

pub(crate) fn validate_rule_inputs(
    rules: &RuleInput,
) -> Result<ValidatedRuleInputs<'_>, StorageError> {
    let mut total = 0u64;
    let override_file = match rules.override_path.as_deref() {
        Some(path) => {
            let size = validate_managed_file(path, MAX_RULE_OVERRIDE_BYTES)?;
            total = total
                .checked_add(size)
                .ok_or_else(|| rules_err("rules_backup_too_large", "规则体积溢出"))?;
            if total > MAX_RULES_TOTAL_BYTES {
                return Err(rules_err("rules_backup_too_large", "规则总体积超限"));
            }
            Some((RULE_OVERRIDE_ENTRY, path, size))
        }
        None => None,
    };
    if rules.subscriptions.len() > MAX_RULE_SUBSCRIPTIONS {
        return Err(rules_err("rules_backup_too_many", "订阅数量超限"));
    }
    let mut names = HashSet::new();
    let mut subs: Vec<(String, &Path, u64)> = Vec::with_capacity(rules.subscriptions.len());
    for sub in &rules.subscriptions {
        if !is_valid_subscription_file_name(&sub.file_name) {
            return Err(rules_err("rules_backup_entry_invalid", "订阅条目名非法"));
        }
        if !names.insert(sub.file_name.as_str()) {
            return Err(rules_err("rules_backup_entry_invalid", "订阅条目重复"));
        }
        let size = validate_managed_file(&sub.path, MAX_RULE_SUB_BYTES)?;
        total = total
            .checked_add(size)
            .ok_or_else(|| rules_err("rules_backup_too_large", "规则体积溢出"))?;
        if total > MAX_RULES_TOTAL_BYTES {
            return Err(rules_err("rules_backup_too_large", "规则总体积超限"));
        }
        subs.push((
            format!("{RULE_SUBSCRIPTIONS_PREFIX}{}", sub.file_name),
            sub.path.as_path(),
            size,
        ));
    }
    subs.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(ValidatedRuleInputs {
        override_file,
        subscriptions: subs,
    })
}

/// 验证包：逐条目检查加密模式、受控名、大小与 SHA-256。
///
/// v1/v3 = 全部 AES-256，必须提供口令；v2/v4 = 全部明文，不要求口令。
/// 混合条目、旧格式被改写、未知键、v1/v2 夹带规则条目一律拒绝。
pub fn verify_package(
    path: &Path,
    password: Option<&str>,
) -> Result<PackageManifest, StorageError> {
    let file = File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("不是有效 ZIP: {e}")))?;
    if zip.len() > MAX_PACKAGE_ENTRIES {
        return Err(StorageError::Invalid(format!(
            "{ERR_TOO_MANY_ENTRIES}: 条目数量超限"
        )));
    }

    // 第一遍：先探测 manifest 条目的加密模式，再决定是否要求口令。
    let manifest_idx = find_manifest_entry(&zip)?;
    let manifest_mode = entry_mode(&mut zip, manifest_idx)?;
    if manifest_mode == EntryMode::Aes256 && password.is_none() {
        return Err(StorageError::Invalid("该备份已加密，需要输入密码".into()));
    }
    if manifest_mode == EntryMode::Aes256 {
        validate_password(password.unwrap_or_default())?;
    }
    let pw = password.unwrap_or_default().as_bytes();
    let (manifest_declared, manifest_compressed) = entry_sizes(&mut zip, manifest_idx)?;
    check_compression_ratio(manifest_declared, manifest_compressed, "manifest")?;
    let manifest_text = read_entry_to_string(
        &mut zip,
        manifest_idx,
        pw,
        manifest_declared,
        MAX_MANIFEST_BYTES,
    )?;
    let manifest = parse_manifest(&manifest_text)?;
    if manifest.encrypted != (manifest_mode == EntryMode::Aes256) {
        return Err(StorageError::Invalid(
            "manifest 与条目加密状态不一致".into(),
        ));
    }

    // 期望条目集合（DB + 照片 + 规则）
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
    for r in manifest
        .rule_override
        .iter()
        .chain(manifest.rule_subscriptions.iter())
    {
        if expected
            .insert(r.entry.clone(), (r.size, r.sha256.as_str()))
            .is_some()
        {
            return Err(rules_err("rules_backup_entry_invalid", "manifest 条目重复"));
        }
    }

    if expected.len().saturating_add(1) > MAX_PACKAGE_ENTRIES {
        return Err(StorageError::Invalid(format!(
            "{ERR_TOO_MANY_ENTRIES}: 条目数量超限"
        )));
    }

    // 第二遍：所有条目必须在期望集合内且与 manifest 同一加密模式。
    let mut seen = HashSet::new();
    for i in 0..zip.len() {
        let name = zip
            .name_for_index(i)
            .ok_or_else(|| StorageError::Invalid("条目名缺失".into()))?
            .to_string();
        if i == manifest_idx {
            continue;
        }
        if !seen.insert(name.clone()) {
            return Err(StorageError::Invalid("ZIP 条目重复".into()));
        }
        let Some(&(size, sha)) = expected.get(&name) else {
            if name.starts_with("rules/") {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    format!("未知条目：{name}"),
                ));
            }
            return Err(StorageError::Invalid(format!("未知条目：{name}")));
        };
        let is_rule = name.starts_with("rules/");
        if entry_mode(&mut zip, i)? != manifest_mode {
            if is_rule {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    format!("规则条目加密状态不一致：{name}"),
                ));
            }
            return Err(StorageError::Invalid("同一包内加密状态不一致".into()));
        }
        if size > domain_limit(&name) {
            return Err(StorageError::Invalid(format!(
                "{}: 条目展开大小超限：{name}",
                domain_limit_code(&name)
            )));
        }
        let (declared_size, compressed_size) = entry_sizes(&mut zip, i)?;
        check_compression_ratio(declared_size, compressed_size, &name)?;
        if declared_size != size {
            return Err(StorageError::Invalid(format!(
                "{ERR_COMPRESSION_RATIO}: 条目展开大小与 manifest 不符：{name}"
            )));
        }
        let (got_size, got_sha) = match hash_zip_entry(&mut zip, i, pw, size) {
            Ok(v) => v,
            Err(e) if is_rule => {
                return Err(rules_err(
                    "rules_backup_corrupt",
                    format!("规则条目校验失败：{name}: {e}"),
                ))
            }
            Err(e) => return Err(e),
        };
        if got_size != size || got_sha != sha {
            if is_rule {
                return Err(rules_err(
                    "rules_backup_corrupt",
                    format!("条目校验失败：{name}"),
                ));
            }
            return Err(StorageError::Invalid(format!(
                "条目校验失败（大小或 SHA-256 不符）：{name}"
            )));
        }
    }
    if seen.len() != expected.len() {
        let missing_rule = expected
            .keys()
            .any(|name| name.starts_with("rules/") && !seen.contains(name));
        if missing_rule {
            return Err(rules_err(
                "rules_backup_corrupt",
                "manifest 声明的规则条目缺失",
            ));
        }
        return Err(StorageError::Invalid("manifest 声明的条目缺失".into()));
    }
    Ok(manifest)
}

/// 只读探测包是否需要口令（不验证内容，供 UI 决定是否弹密码框）。
pub fn package_is_encrypted(path: &Path) -> Result<bool, StorageError> {
    let file = File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("不是有效 ZIP: {e}")))?;
    let idx = find_manifest_entry(&zip)?;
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
    extract_photos_verified(path, password, out_dir, &manifest)
}

/// 同 [`extract_photos`]，但复用调用方刚由 [`verify_package`] 得到的清单，
/// 不再重复整包校验；仅限同进程预检在包未变更的同一路径上使用。
pub(crate) fn extract_photos_verified(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
    manifest: &PackageManifest,
) -> Result<Vec<PhotoEntry>, StorageError> {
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
/// 只允许 `/` 分隔的非空普通段；拒绝绝对路径、`..`、反斜杠、冒号与控制字符，
/// 且每段必须是单一 `Component::Normal`，防止 Windows 上 `C:evil.txt` 之类的
/// 盘符前缀在 `PathBuf::push` 时替换掉前面的目录（ADR-0050 D3）。
pub(crate) fn safe_photo_key(key: &str) -> Result<PathBuf, StorageError> {
    if key.is_empty()
        || key.len() > 256
        || key.contains('\\')
        || key.contains(':')
        || key.starts_with('/')
    {
        return Err(StorageError::Invalid("照片键非法".into()));
    }
    let mut out = PathBuf::new();
    for part in key.split('/') {
        if part.is_empty() || part == "." || part == ".." || part.chars().any(|c| c.is_control()) {
            return Err(StorageError::Invalid("照片键非法".into()));
        }
        let mut components = Path::new(part).components();
        match (components.next(), components.next()) {
            (Some(Component::Normal(_)), None) => {}
            _ => return Err(StorageError::Invalid("照片键非法".into())),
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
    extract_database_verified(path, password, out_db, &manifest)?;
    Ok(manifest)
}

/// 同 [`extract_database`]，但复用调用方刚由 [`verify_package`] 得到的清单，
/// 不再重复整包校验；仅限同进程预检在包未变更的同一路径上使用。
pub(crate) fn extract_database_verified(
    path: &Path,
    password: Option<&str>,
    out_db: &Path,
    manifest: &PackageManifest,
) -> Result<(), StorageError> {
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
    Ok(())
}

/// 提取受管规则条目到 `out_dir`（固定相对布局：`auto_overrides.ini` 与
/// `subscriptions/<64hex>.json`）。
///
/// 先完整验证包（大小/哈希/加密模式），再逐条目限长解密、校验并落盘到私有
/// 暂存；绝不读取/写出任何未在 manifest 声明的规则路径，不跟随符号链接。
pub fn extract_rules(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
) -> Result<PackageManifest, StorageError> {
    let manifest = verify_package(path, password)?;
    extract_rules_verified(path, password, out_dir, &manifest)?;
    Ok(manifest)
}

/// 同 [`extract_rules`]，但复用调用方刚由 [`verify_package`] 得到的清单，
/// 不再重复整包校验；仅限同进程预检在包未变更的同一路径上使用。
pub(crate) fn extract_rules_verified(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
    manifest: &PackageManifest,
) -> Result<(), StorageError> {
    ensure_safe_dir(out_dir)?;
    if !is_rules_version(manifest.version) {
        return Ok(());
    }
    let pw = password.unwrap_or_default().as_bytes();
    let file = File::open(path)?;
    let mut zip = ZipArchive::new(BufReader::new(file))
        .map_err(|e| StorageError::Invalid(format!("不是有效 ZIP: {e}")))?;
    if let Some(entry) = manifest.rule_override.as_ref() {
        if entry.entry != RULE_OVERRIDE_ENTRY {
            return Err(rules_err("rules_backup_entry_invalid", "覆盖条目名非法"));
        }
        let idx = find_entry(&zip, &entry.entry)?;
        let bytes = read_rule_entry(&mut zip, idx, pw, entry.size, &entry.sha256)?;
        write_new_file_synced(&out_dir.join("auto_overrides.ini"), &bytes, "覆盖条目")?;
    }
    if !manifest.rule_subscriptions.is_empty() {
        let subs_dir = out_dir.join("subscriptions");
        ensure_safe_dir(&subs_dir)?;
        for entry in &manifest.rule_subscriptions {
            let Some(name) = subscription_file_name(&entry.entry) else {
                return Err(rules_err("rules_backup_entry_invalid", "订阅条目名非法"));
            };
            let idx = find_entry(&zip, &entry.entry)?;
            let bytes = read_rule_entry(&mut zip, idx, pw, entry.size, &entry.sha256)?;
            write_new_file_synced(&subs_dir.join(name), &bytes, "订阅条目")?;
        }
        sync_dir(&subs_dir);
    }
    sync_dir(out_dir);
    Ok(())
}

// ---------- 内部辅助 ----------

pub(crate) fn validate_password(password: &str) -> Result<(), StorageError> {
    if password.trim().is_empty() || password.chars().count() < MIN_PASSWORD_CHARS {
        return Err(StorageError::Invalid(format!(
            "备份口令至少 {MIN_PASSWORD_CHARS} 个字符"
        )));
    }
    Ok(())
}

pub(crate) fn validate_db_size(size: u64) -> Result<(), StorageError> {
    if size == 0 {
        return Err(StorageError::Invalid("源库为空".into()));
    }
    if size > MAX_DB_BYTES {
        return Err(StorageError::Invalid(format!(
            "{ERR_DB_TOO_LARGE}: DB 大小超限"
        )));
    }
    Ok(())
}

pub(crate) fn validate_photos(photos: &[PhotoInput]) -> Result<Vec<u64>, StorageError> {
    if photos.len() > MAX_PHOTOS {
        return Err(StorageError::Invalid(format!(
            "{ERR_TOO_MANY_PHOTOS}: 照片数量超限"
        )));
    }
    let mut keys = HashSet::new();
    let mut sizes = Vec::with_capacity(photos.len());
    for p in photos {
        if p.key.is_empty() || p.key.len() > 256 || p.key.chars().any(|c| c.is_control()) {
            return Err(StorageError::Invalid("照片标识非法".into()));
        }
        if !keys.insert(p.key.as_str()) {
            return Err(StorageError::Invalid("照片标识重复".into()));
        }
        let meta = fs::symlink_metadata(&p.path)?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(StorageError::Invalid("照片路径不是普通文件".into()));
        }
        if meta.len() > MAX_PHOTO_BYTES {
            return Err(StorageError::Invalid(format!(
                "{ERR_PHOTO_TOO_LARGE}: 单张照片大小超限"
            )));
        }
        sizes.push(meta.len());
    }
    Ok(sizes)
}

pub(crate) fn ensure_sqlite_file(path: &Path) -> Result<(), StorageError> {
    let mut f = File::open(path)?;
    let mut header = [0u8; 16];
    f.read_exact(&mut header)
        .map_err(|_| StorageError::Invalid("源库不是有效 SQLite 文件".into()))?;
    if &header != b"SQLite format 3\0" {
        return Err(StorageError::Invalid("源库不是 SQLite 3 文件".into()));
    }
    Ok(())
}

pub(crate) fn path_str(p: &Path) -> Result<&str, StorageError> {
    p.to_str()
        .ok_or_else(|| StorageError::Invalid("路径包含非 UTF-8 字符".into()))
}

#[cfg(test)]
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

pub(crate) fn hash_bytes(bytes: &[u8]) -> (u64, String) {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    (bytes.len() as u64, hex(&hasher.finalize()))
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0x0f) as usize] as char);
    }
    s
}

pub(crate) fn read_rule_entry<R: Read + std::io::Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
    password: &[u8],
    expected_size: u64,
    expected_sha: &str,
) -> Result<Vec<u8>, StorageError> {
    let mut entry = zip
        .by_index_decrypt(idx, password)
        .map_err(|_| rules_err("rules_backup_corrupt", "解密规则条目失败"))?;
    let mut out = Vec::new();
    entry
        .by_ref()
        .take(expected_size.saturating_add(1))
        .read_to_end(&mut out)
        .map_err(|_| rules_err("rules_backup_corrupt", "读取规则条目失败"))?;
    if out.len() as u64 != expected_size {
        return Err(rules_err("rules_backup_corrupt", "规则条目大小不符"));
    }
    let (size, sha) = hash_bytes(&out);
    if size != expected_size || sha != expected_sha {
        return Err(rules_err(
            "rules_backup_corrupt",
            "规则条目大小或 SHA-256 不符",
        ));
    }
    Ok(out)
}

pub(crate) fn ensure_safe_dir(path: &Path) -> Result<(), StorageError> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    "暂存目录不是真实目录",
                ));
            }
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            fs::create_dir_all(path)?;
            Ok(())
        }
        Err(e) => Err(e.into()),
    }
}

pub(crate) fn write_new_file_synced(
    path: &Path,
    bytes: &[u8],
    what: &str,
) -> Result<(), StorageError> {
    if fs::symlink_metadata(path).is_ok() {
        return Err(rules_err(
            "rules_backup_entry_invalid",
            format!("{what}目标已存在或不是普通文件"),
        ));
    }
    let mut f = File::create(path)?;
    f.write_all(bytes)?;
    f.flush()?;
    f.sync_all()?;
    Ok(())
}

pub(crate) fn sync_dir(path: &Path) {
    if let Ok(f) = File::open(path) {
        let _ = f.sync_all();
    }
}

fn manifest_to_text(m: &PackageManifest) -> String {
    let mut s = String::new();
    s.push_str("rstar-backup\n");
    let _ = writeln!(s, "version={}", m.version);
    if m.version == PACKAGE_VERSION_PLAIN || m.version == PACKAGE_VERSION_RULES_PLAIN {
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
    if is_rules_version(m.version) {
        match m.rule_override.as_ref() {
            Some(o) => {
                let _ = writeln!(s, "rule_override_present=1");
                let _ = writeln!(s, "rule_override_size={}", o.size);
                let _ = writeln!(s, "rule_override_sha256={}", o.sha256);
            }
            None => {
                let _ = writeln!(s, "rule_override_present=0");
            }
        }
        let _ = writeln!(s, "rule_subscription_count={}", m.rule_subscriptions.len());
        for r in &m.rule_subscriptions {
            let _ = writeln!(s, "rule_subscription={}\t{}\t{}", r.entry, r.size, r.sha256);
        }
    }
    s
}

fn is_strict_scalar_key(k: &str) -> bool {
    matches!(
        k,
        "version"
            | "encryption"
            | "created_ms"
            | "db_entry"
            | "db_size"
            | "db_sha256"
            | "photo_count"
            | "rule_override_present"
            | "rule_override_size"
            | "rule_override_sha256"
            | "rule_subscription_count"
    )
}

fn parse_manifest(text: &str) -> Result<PackageManifest, StorageError> {
    if text.len() as u64 > MAX_MANIFEST_BYTES {
        return Err(StorageError::Invalid(format!(
            "{ERR_MANIFEST_TOO_LARGE}: manifest 超限"
        )));
    }
    let mut lines = text.split('\n');
    if lines.next() != Some("rstar-backup") {
        return Err(StorageError::Invalid("manifest 头无效".into()));
    }
    let mut raw: Vec<(&str, &str)> = Vec::new();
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
        raw.push((k, v));
    }
    // 先用最后出现的 version 决定严格/宽松策略；v3/v4 重复任何标量键都会在下面拒绝。
    let version_str = raw
        .iter()
        .rev()
        .find(|(k, _)| *k == "version")
        .map(|(_, v)| *v)
        .ok_or_else(|| StorageError::Invalid("manifest 缺 version".into()))?;
    let version: u32 = version_str
        .parse()
        .map_err(|_| StorageError::Invalid("manifest version 非法".into()))?;
    if !(1..=4).contains(&version) {
        return Err(StorageError::Invalid(format!(
            "不支持的备份格式版本：{version}"
        )));
    }
    let strict = is_rules_version(version);
    let mut seen_scalars: HashSet<&str> = HashSet::new();

    let mut encryption: Option<String> = None;
    let mut created_ms: Option<i64> = None;
    let mut db_entry: Option<String> = None;
    let mut db_size: Option<u64> = None;
    let mut db_sha256: Option<String> = None;
    let mut photo_count: Option<usize> = None;
    let mut photos = Vec::new();
    let mut seen_keys = HashSet::new();
    let mut rule_override_present: Option<bool> = None;
    let mut rule_override_size: Option<u64> = None;
    let mut rule_override_sha256: Option<String> = None;
    let mut rule_subscription_count: Option<usize> = None;
    let mut rule_subscriptions: Vec<RuleFileEntry> = Vec::new();
    let mut seen_rule_entries = HashSet::new();

    for (k, v) in raw {
        if strict && is_strict_scalar_key(k) && !seen_scalars.insert(k) {
            return Err(rules_err(
                "rules_backup_entry_invalid",
                "manifest 标量键重复",
            ));
        }
        match k {
            "version" => {
                // 已在上面解析；严格模式已检查重复，宽松模式后者覆盖前者。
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
                    return Err(StorageError::Invalid(format!(
                        "{ERR_PHOTO_TOO_LARGE}: photo 大小超限"
                    )));
                }
                validate_hash(sha)?;
                if key.is_empty() || key.len() > 256 || key.chars().any(|c| c.is_control()) {
                    return Err(StorageError::Invalid("photo 标识非法".into()));
                }
                if !seen_keys.insert(key.to_string()) {
                    return Err(StorageError::Invalid("photo 标识重复".into()));
                }
                if photos.len() >= MAX_PHOTOS {
                    return Err(StorageError::Invalid(format!(
                        "{ERR_TOO_MANY_PHOTOS}: 照片数量超限"
                    )));
                }
                photos.push(PhotoEntry {
                    entry: entry.to_string(),
                    key: key.to_string(),
                    size,
                    sha256: sha.to_string(),
                });
            }
            "rule_override_present" if strict => {
                let present = match v {
                    "0" => false,
                    "1" => true,
                    _ => {
                        return Err(rules_err(
                            "rules_backup_entry_invalid",
                            "rule_override_present 非法",
                        ))
                    }
                };
                rule_override_present = Some(present);
            }
            "rule_override_size" if strict => {
                let n: u64 = v.parse().map_err(|_| {
                    rules_err("rules_backup_entry_invalid", "rule_override_size 非法")
                })?;
                rule_override_size = Some(n);
            }
            "rule_override_sha256" if strict => {
                validate_hash(v)
                    .map_err(|_| rules_err("rules_backup_entry_invalid", "覆盖哈希非法"))?;
                rule_override_sha256 = Some(v.to_string());
            }
            "rule_subscription_count" if strict => {
                let n: usize = v.parse().map_err(|_| {
                    rules_err("rules_backup_entry_invalid", "rule_subscription_count 非法")
                })?;
                rule_subscription_count = Some(n);
            }
            "rule_subscription" if strict => {
                let mut it = v.splitn(3, '\t');
                let entry = it.next().unwrap_or_default();
                let size = it
                    .next()
                    .ok_or_else(|| rules_err("rules_backup_entry_invalid", "订阅行缺大小"))?;
                let sha = it
                    .next()
                    .ok_or_else(|| rules_err("rules_backup_entry_invalid", "订阅行缺哈希"))?;
                let Some(name) = subscription_file_name(entry) else {
                    return Err(rules_err("rules_backup_entry_invalid", "订阅条目名非法"));
                };
                if !seen_rule_entries.insert(entry.to_string()) {
                    return Err(rules_err("rules_backup_entry_invalid", "订阅条目重复"));
                }
                let size: u64 = size
                    .parse()
                    .map_err(|_| rules_err("rules_backup_entry_invalid", "订阅大小非法"))?;
                if size > MAX_RULE_SUB_BYTES {
                    return Err(rules_err("rules_backup_too_large", "订阅大小超限"));
                }
                validate_hash(sha)
                    .map_err(|_| rules_err("rules_backup_entry_invalid", "订阅哈希非法"))?;
                let _ = name;
                rule_subscriptions.push(RuleFileEntry {
                    entry: entry.to_string(),
                    size,
                    sha256: sha.to_string(),
                });
            }
            "rule_override_present"
            | "rule_override_size"
            | "rule_override_sha256"
            | "rule_subscription_count"
            | "rule_subscription" => {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    "旧版 manifest 不接受规则键",
                ));
            }
            _ => return Err(StorageError::Invalid(format!("manifest 未知键：{k}"))),
        }
    }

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
        PACKAGE_VERSION_RULES => {
            if encryption.is_some() {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    "v3 manifest 不接受 encryption 键",
                ));
            }
            true
        }
        PACKAGE_VERSION_RULES_PLAIN => {
            if encryption.as_deref() != Some("none") {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    "v4 manifest 必须声明 encryption=none",
                ));
            }
            false
        }
        _ => unreachable!(),
    };

    let (rule_override, rule_subscriptions) = if strict {
        let present = rule_override_present.ok_or_else(|| {
            rules_err(
                "rules_backup_entry_invalid",
                "manifest 缺 rule_override_present",
            )
        })?;
        let override_entry = if present {
            let size = rule_override_size.ok_or_else(|| {
                rules_err("rules_backup_entry_invalid", "present=1 缺 override_size")
            })?;
            let sha = rule_override_sha256.clone().ok_or_else(|| {
                rules_err("rules_backup_entry_invalid", "present=1 缺 override_sha256")
            })?;
            if size > MAX_RULE_OVERRIDE_BYTES {
                return Err(rules_err("rules_backup_too_large", "覆盖文件大小超限"));
            }
            Some(RuleFileEntry {
                entry: RULE_OVERRIDE_ENTRY.to_string(),
                size,
                sha256: sha,
            })
        } else {
            if rule_override_size.is_some() || rule_override_sha256.is_some() {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    "present=0 不接受 override size/sha",
                ));
            }
            None
        };
        let count = rule_subscription_count.ok_or_else(|| {
            rules_err(
                "rules_backup_entry_invalid",
                "manifest 缺 rule_subscription_count",
            )
        })?;
        if count > MAX_RULE_SUBSCRIPTIONS {
            return Err(rules_err("rules_backup_too_many", "订阅数量超限"));
        }
        if count != rule_subscriptions.len() {
            return Err(rules_err(
                "rules_backup_entry_invalid",
                "rule_subscription_count 与清单不一致",
            ));
        }
        if rule_subscriptions.len() > MAX_RULE_SUBSCRIPTIONS {
            return Err(rules_err("rules_backup_too_many", "订阅数量超限"));
        }
        let rules_total = override_entry
            .as_ref()
            .map(|o| o.size)
            .unwrap_or(0)
            .checked_add(
                rule_subscriptions
                    .iter()
                    .try_fold(0u64, |acc, s| acc.checked_add(s.size))
                    .ok_or_else(|| rules_err("rules_backup_too_large", "规则体积溢出"))?,
            )
            .ok_or_else(|| rules_err("rules_backup_too_large", "规则体积溢出"))?;
        if rules_total > MAX_RULES_TOTAL_BYTES {
            return Err(rules_err("rules_backup_too_large", "规则总体积超限"));
        }
        (override_entry, rule_subscriptions)
    } else {
        (None, Vec::new())
    };

    let db_entry = db_entry.ok_or_else(|| StorageError::Invalid("manifest 缺 db_entry".into()))?;
    if db_entry != DB_ENTRY {
        return Err(StorageError::Invalid("db_entry 非法".into()));
    }
    let db_size = db_size.ok_or_else(|| StorageError::Invalid("manifest 缺 db_size".into()))?;
    if db_size == 0 {
        return Err(StorageError::Invalid("db_size 非法".into()));
    }
    if db_size > MAX_DB_BYTES {
        return Err(StorageError::Invalid(format!(
            "{ERR_DB_TOO_LARGE}: db_size 超限"
        )));
    }
    let db_sha256 =
        db_sha256.ok_or_else(|| StorageError::Invalid("manifest 缺 db_sha256".into()))?;
    validate_hash(&db_sha256)?;
    let photo_count =
        photo_count.ok_or_else(|| StorageError::Invalid("manifest 缺 photo_count".into()))?;
    if photo_count > MAX_PHOTOS || photos.len() > MAX_PHOTOS {
        return Err(StorageError::Invalid(format!(
            "{ERR_TOO_MANY_PHOTOS}: 照片数量超限"
        )));
    }
    if photo_count != photos.len() {
        return Err(StorageError::Invalid("photo_count 与清单不一致".into()));
    }
    let entry_count = 1usize
        .checked_add(1)
        .and_then(|n| n.checked_add(photos.len()))
        .and_then(|n| n.checked_add(usize::from(rule_override.is_some())))
        .and_then(|n| n.checked_add(rule_subscriptions.len()))
        .ok_or_else(|| StorageError::Invalid(format!("{ERR_PACKAGE_OVERFLOW}: 条目数溢出")))?;
    if entry_count > MAX_PACKAGE_ENTRIES {
        return Err(StorageError::Invalid(format!(
            "{ERR_TOO_MANY_ENTRIES}: 条目数量超限"
        )));
    }
    let mut total = db_size;
    for size in rule_override
        .iter()
        .map(|r| r.size)
        .chain(rule_subscriptions.iter().map(|r| r.size))
        .chain(photos.iter().map(|p| p.size))
    {
        total = total
            .checked_add(size)
            .ok_or_else(|| StorageError::Invalid(format!("{ERR_PACKAGE_OVERFLOW}: 包体积溢出")))?;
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
        rule_override,
        rule_subscriptions,
    })
}

pub(crate) fn valid_photo_entry(name: &str) -> bool {
    let Some(rest) = name.strip_prefix("photos/") else {
        return false;
    };
    let Some(num) = rest.strip_suffix(".bin") else {
        return false;
    };
    num.len() == 8 && num.bytes().all(|b| b.is_ascii_digit())
}

pub(crate) fn validate_hash(sha: &str) -> Result<(), StorageError> {
    if sha.len() != 64
        || !sha
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err(StorageError::Invalid("SHA-256 格式非法".into()));
    }
    Ok(())
}

pub(crate) fn entry_options<'a>(password: Option<&'a str>) -> FileOptions<'a, ()> {
    let opts = FileOptions::default().compression_method(CompressionMethod::Deflated);
    match password {
        Some(password) => opts.with_aes_encryption(AesMode::Aes256, password),
        None => opts,
    }
}

pub(crate) fn write_bytes_entry<W: Write + std::io::Seek>(
    writer: &mut ZipWriter<W>,
    name: &str,
    bytes: &[u8],
    password: Option<&str>,
) -> Result<u64, StorageError> {
    writer
        .start_file(name, entry_options(password))
        .map_err(|e| StorageError::Invalid(format!("写条目 {name} 失败: {e}")))?;
    writer.write_all(bytes)?;
    Ok(bytes.len() as u64)
}

pub(crate) fn write_file_entry<W: Write + std::io::Seek>(
    writer: &mut ZipWriter<W>,
    name: &str,
    path: &Path,
    password: Option<&str>,
    expected_size: u64,
    limit: u64,
) -> Result<(u64, String), StorageError> {
    writer
        .start_file(name, entry_options(password))
        .map_err(|e| StorageError::Invalid(format!("写条目 {name} 失败: {e}")))?;
    let mut src = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = src.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total = total.checked_add(n as u64).ok_or_else(|| {
            StorageError::Invalid(format!("{ERR_PACKAGE_OVERFLOW}: 条目大小溢出"))
        })?;
        if total > limit {
            return Err(StorageError::Invalid(format!("条目流式大小超限：{name}")));
        }
        hasher.update(&buf[..n]);
        writer.write_all(&buf[..n])?;
    }
    if total != expected_size {
        return Err(StorageError::Invalid(format!(
            "文件大小在校验后变化：{name}"
        )));
    }
    Ok((total, hex(&hasher.finalize())))
}

pub(crate) fn find_entry<R: Read + std::io::Seek>(
    zip: &ZipArchive<R>,
    name: &str,
) -> Result<usize, StorageError> {
    (0..zip.len())
        .find(|&i| zip.name_for_index(i) == Some(name))
        .ok_or_else(|| StorageError::Invalid(format!("缺少条目：{name}")))
}

fn find_manifest_entry<R: Read + std::io::Seek>(
    zip: &ZipArchive<R>,
) -> Result<usize, StorageError> {
    let mut found = None;
    for i in 0..zip.len() {
        let Some(name) = zip.name_for_index(i) else {
            continue;
        };
        if name == MANIFEST_ENTRY || name == LEGACY_MANIFEST_ENTRY {
            if found.is_some() {
                return Err(StorageError::Invalid("manifest 条目重复".into()));
            }
            found = Some(i);
        }
    }
    found.ok_or_else(|| StorageError::Invalid("缺少 manifest 条目".into()))
}

pub(crate) fn entry_sizes<R: Read + std::io::Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
) -> Result<(u64, u64), StorageError> {
    let entry = zip
        .by_index_raw(idx)
        .map_err(|e| StorageError::Invalid(format!("读取条目失败: {e}")))?;
    Ok((entry.size(), entry.compressed_size()))
}

pub(crate) fn check_compression_ratio(
    uncompressed: u64,
    compressed: u64,
    name: &str,
) -> Result<(), StorageError> {
    if uncompressed > RATIO_CHECK_MIN_BYTES
        && (compressed == 0 || uncompressed > compressed.saturating_mul(MAX_COMPRESSION_RATIO))
    {
        return Err(StorageError::Invalid(format!(
            "{ERR_COMPRESSION_RATIO}: 条目压缩比异常：{name}"
        )));
    }
    Ok(())
}

fn domain_limit(name: &str) -> u64 {
    if name == DB_ENTRY {
        MAX_DB_BYTES
    } else if name.starts_with("photos/") {
        MAX_PHOTO_BYTES
    } else if name == RULE_OVERRIDE_ENTRY {
        MAX_RULE_OVERRIDE_BYTES
    } else if name.starts_with(RULE_SUBSCRIPTIONS_PREFIX) {
        MAX_RULE_SUB_BYTES
    } else {
        MAX_MANIFEST_BYTES
    }
}

fn domain_limit_code(name: &str) -> &'static str {
    if name == DB_ENTRY {
        ERR_DB_TOO_LARGE
    } else if name.starts_with("photos/") {
        ERR_PHOTO_TOO_LARGE
    } else if name.starts_with("rules/") {
        "rules_backup_too_large"
    } else {
        ERR_MANIFEST_TOO_LARGE
    }
}

/// 条目加密模式；非 AES 的加密（ZipCrypto）拒绝。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EntryMode {
    Plain,
    Aes256,
}

pub(crate) fn entry_mode<R: Read + std::io::Seek>(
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

pub(crate) fn read_entry_to_string<R: Read + std::io::Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
    password: &[u8],
    expected_size: u64,
    limit: u64,
) -> Result<String, StorageError> {
    let cap = expected_size.min(limit);
    let mut entry = zip
        .by_index_decrypt(idx, password)
        .map_err(|e| StorageError::Invalid(format!("解密失败（口令错误或包损坏）: {e}")))?;
    let mut out = Vec::new();
    let n = entry
        .by_ref()
        .take(cap + 1)
        .read_to_end(&mut out)
        .map_err(|e| StorageError::Invalid(format!("读取 manifest 失败: {e}")))?;
    if n as u64 > limit {
        return Err(StorageError::Invalid(format!(
            "{ERR_MANIFEST_TOO_LARGE}: manifest 超限"
        )));
    }
    if n as u64 != expected_size {
        return Err(StorageError::Invalid(format!(
            "{ERR_COMPRESSION_RATIO}: manifest 展开大小与声明不符"
        )));
    }
    String::from_utf8(out).map_err(|_| StorageError::Invalid("manifest 不是 UTF-8".into()))
}

pub(crate) fn hash_zip_entry<R: Read + std::io::Seek>(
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
        if total > expected_size {
            return Err(StorageError::Invalid(format!(
                "{ERR_COMPRESSION_RATIO}: 条目展开大小与 manifest 不符"
            )));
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

    fn hidden_work_leftovers(dir: &Path) -> Vec<String> {
        fs::read_dir(dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().to_string())
            .filter(|n| n.starts_with(".rstar-"))
            .collect()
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
            "INSERT INTO configs(key, value) VALUES
                 ('alipan_token_bundle', 'SECRET-TOKEN-XYZ'),
                 ('alipan_refresh_token', 'SECRET-REFRESH'),
                 ('alipan_drive_id', 'SECRET-DRIVE'),
                 ('network_enabled', '0'),
                 ('fx_enabled', '1'),
                 ('holiday_online_enabled', '1'),
                 ('backup_last_ms', '123'),
                 ('backup_db_dirty_seq', '9'),
                 ('photo_sync_enabled', '1'),
                 ('photo_sync_last_ms', '456'),
                 ('cloud_last_bundle_name', 'old.rstar'),
                 ('fx_last_sync_ms', '789'),
                 ('holiday_2027', 'cache'),
                 ('auto_draft_expense', 'draft'),
                 ('ocr_draft_currency:0', 'CNY'),
                 ('alipan_last_error', 'boom'),
                 ('alipan_auto', '1'),
                 ('alipan_keep', '7'),
                 ('alipan_upload_mode', 'rstar'),
                 ('cloud_include_bundle', '1'),
                 ('backup_wifi_only', '1'),
                 ('fx_recent_currency_ids', '[0]'),
                 ('month_start', '1'),
                 ('theme_mode', 'dark'),
                 ('unknown_future_key', 'keep-me');
             INSERT INTO accounts(id, book_id, name, opening_balance_cents, balance_cents)
                 VALUES (1, 1, '合成现金', 10000, 8800);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 1, 0, 1000, 1200, 1);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id, deleted)
                 VALUES (2, 1, 0, 2000, 999, 1, 1);",
        )
        .unwrap();
    }

    fn input_file(dir: &Path, rel: &str, bytes: &[u8]) -> PathBuf {
        let path = dir.join("inputs").join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(&path, bytes).unwrap();
        path
    }

    fn photo_input(dir: &Path, idx: usize, key: &str, bytes: &[u8]) -> PhotoInput {
        PhotoInput {
            key: key.to_string(),
            path: input_file(dir, &format!("photos/{idx}.bin"), bytes),
        }
    }

    fn admin_photos(dir: &Path) -> Vec<PhotoInput> {
        let a = b"\x89PNG\r\n\x1a\nsynthetic-photo-A";
        let b = b"\xff\xd8\xff\xe0synthetic-photo-B";
        vec![
            photo_input(dir, 0, "2026/11/receipt-a.png", a),
            photo_input(dir, 1, "2026/11/receipt-b.jpg", b),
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
        let photos = admin_photos(&dir);
        let out = dir.join("backup.rstar");
        let written = write_package(
            &db,
            &photos,
            &RuleInput::empty(),
            &out,
            Some("correct horse battery"),
            1_700_000_000_000,
        )
        .unwrap();
        assert_eq!(written.manifest.version, PACKAGE_VERSION_RULES);
        assert_eq!(written.manifest.photos.len(), 2);

        // 每个条目都是 AES-256 加密，且同内容两次输出不同（新盐）
        let raw = fs::read(&out).unwrap();
        let mut zip = ZipArchive::new(std::io::Cursor::new(raw.clone())).unwrap();
        assert_eq!(zip.len(), 4);
        assert_eq!(
            zip.name_for_index(zip.len() - 1),
            Some(MANIFEST_ENTRY),
            "manifest 必须最后写入"
        );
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
            &RuleInput::empty(),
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
        let mut configs = HashMap::new();
        {
            let mut stmt = conn
                .prepare("SELECT key, value FROM configs ORDER BY key")
                .unwrap();
            let rows = stmt
                .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
                .unwrap();
            for row in rows {
                let (key, value) = row.unwrap();
                assert!(
                    !crate::backup::is_excluded_config_key(&key),
                    "排除键不得入包：{key}"
                );
                configs.insert(key, value);
            }
        }
        for key in [
            "alipan_token_bundle",
            "alipan_refresh_token",
            "alipan_drive_id",
            "network_enabled",
            "fx_enabled",
            "holiday_online_enabled",
            "backup_last_ms",
            "backup_db_dirty_seq",
            "photo_sync_last_ms",
            "cloud_last_bundle_name",
            "fx_last_sync_ms",
            "holiday_2027",
            "auto_draft_expense",
            "ocr_draft_currency:0",
            "alipan_last_error",
        ] {
            assert!(!configs.contains_key(key), "排除键仍入包：{key}");
        }
        for (key, expected) in [
            ("alipan_auto", "1"),
            ("alipan_keep", "7"),
            ("alipan_upload_mode", "rstar"),
            ("cloud_include_bundle", "1"),
            ("backup_wifi_only", "1"),
            ("fx_recent_currency_ids", "[0]"),
            ("month_start", "1"),
            ("theme_mode", "dark"),
            ("unknown_future_key", "keep-me"),
        ] {
            assert_eq!(
                configs.get(key).map(String::as_str),
                Some(expected),
                "保留键应随包：{key}"
            );
        }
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
        assert!(!hay.contains("SECRET-REFRESH"));
        assert!(!hay.contains("alipan_token_bundle"));
        assert!(!hay.contains("network_enabled"));
        assert!(!hay.contains("backup_last_ms"));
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
        let mut inputs: Vec<PhotoInput> = Vec::new();
        for (i, key) in keys.iter().enumerate() {
            let bytes: &[u8] = match i {
                50 | 51 => &bytes_a,
                52 => &bytes_b,
                _ => b"photo",
            };
            inputs.push(photo_input(&dir, i, key, bytes));
        }
        let out = dir.join("many.rstar");
        let written = write_package(
            &db,
            &inputs,
            &RuleInput::empty(),
            &out,
            Some("correct horse battery"),
            42,
        )
        .unwrap();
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
            rule_override: None,
            rule_subscriptions: Vec::new(),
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
        write_package(
            &db,
            &[],
            &RuleInput::empty(),
            &out,
            Some("correct horse battery"),
            1,
        )
        .unwrap();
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
                let idx = find_manifest_entry(&a).unwrap();
                let (declared, _) = entry_sizes(&mut a, idx).unwrap();
                read_entry_to_string(
                    &mut a,
                    idx,
                    "correct horse battery".as_bytes(),
                    declared,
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
        let photos = [photo_input(&dir, 0, "book_1/receipt.png", b"plain-photo")];
        let out = dir.join("plain.rstar");
        let written = write_package(
            &db,
            &photos,
            &RuleInput::empty(),
            &out,
            None,
            1_700_000_000_000,
        )
        .unwrap();
        assert_eq!(written.manifest.version, PACKAGE_VERSION_RULES_PLAIN);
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
        let written = write_package(
            &db,
            &[],
            &RuleInput::empty(),
            &out,
            Some("correct horse battery"),
            1,
        )
        .unwrap();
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
        assert!(write_package(&db, &[], &RuleInput::empty(), &out, Some("short"), 1).is_err());
        // 重复照片标识
        let a = photo_input(&dir, 0, "same", b"a");
        assert!(write_package(
            &db,
            &[a.clone(), a],
            &RuleInput::empty(),
            &out,
            Some("correct horse battery"),
            1
        )
        .is_err());
        // 控制字符
        let ctrl = photo_input(&dir, 1, "bad\nkey", b"a");
        assert!(write_package(
            &db,
            &[ctrl],
            &RuleInput::empty(),
            &out,
            Some("correct horse battery"),
            1
        )
        .is_err());
        // 非 SQLite
        let fake = dir.join("fake.db");
        fs::write(&fake, b"not sqlite").unwrap();
        assert!(write_package(
            &fake,
            &[],
            &RuleInput::empty(),
            &out,
            Some("correct horse battery"),
            1
        )
        .is_err());
        let _ = fs::remove_dir_all(dir);
    }

    fn sub_name(ch: char) -> String {
        format!("{}.json", std::iter::repeat_n(ch, 64).collect::<String>())
    }

    fn plain_v4_zip(path: &Path, db: &Path, rule_lines: &str, entries: &[(&str, Vec<u8>, bool)]) {
        let db_bytes = fs::read(db).unwrap();
        let (db_size, db_sha) = hash_bytes(&db_bytes);
        let manifest = format!(
            "rstar-backup\nversion=4\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size={db_size}\ndb_sha256={db_sha}\nphoto_count=0\n{rule_lines}"
        );
        let f = File::create(path).unwrap();
        let mut w = ZipWriter::new(BufWriter::new(f));
        let plain = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        w.start_file(MANIFEST_ENTRY, plain).unwrap();
        w.write_all(manifest.as_bytes()).unwrap();
        w.start_file(DB_ENTRY, plain).unwrap();
        w.write_all(&db_bytes).unwrap();
        let pw = "correct horse battery";
        for (name, bytes, encrypted) in entries {
            if *encrypted {
                let opts = SimpleFileOptions::default()
                    .compression_method(CompressionMethod::Deflated)
                    .with_aes_encryption(AesMode::Aes256, pw);
                w.start_file(*name, opts).unwrap();
            } else {
                w.start_file(*name, plain).unwrap();
            }
            w.write_all(bytes).unwrap();
        }
        w.finish().unwrap();
    }

    #[test]
    fn rules_v3_v4_roundtrip_manifest_and_extract() {
        let dir = temp_dir("rules-roundtrip");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let override_bytes = b"[meta]\nschema = 1\n";
        let sub_a = b"{\"storageVersion\":1,\"enabled\":true}";
        let sub_b = b"{\"storageVersion\":1,\"enabled\":false}";
        let name_a = sub_name('a');
        let name_b = sub_name('b');
        let override_path = input_file(&dir, "rules/auto_overrides.ini", override_bytes);
        let sub_b_path = input_file(&dir, &format!("rules/{name_b}"), sub_b);
        let sub_a_path = input_file(&dir, &format!("rules/{name_a}"), sub_a);
        let subs = [
            RuleSubscriptionInput {
                file_name: name_b.clone(),
                path: sub_b_path,
            },
            RuleSubscriptionInput {
                file_name: name_a.clone(),
                path: sub_a_path,
            },
        ];
        let input = RuleInput {
            override_path: Some(override_path),
            subscriptions: subs.to_vec(),
        };
        let out = dir.join("v3.rstar");
        let written =
            write_package(&db, &[], &input, &out, Some("correct horse battery"), 123).unwrap();
        let m = &written.manifest;
        assert_eq!(m.version, PACKAGE_VERSION_RULES);
        assert!(m.encrypted);
        assert!(m.has_rules_section());
        assert!(m.rule_override_present());
        assert_eq!(m.rule_subscription_count(), 2);
        assert_eq!(
            m.rule_subscriptions[0].entry,
            format!("rules/subscriptions/{name_a}")
        );
        assert_eq!(
            m.rule_subscriptions[1].entry,
            format!("rules/subscriptions/{name_b}")
        );
        assert_eq!(m.rule_override.as_ref().unwrap().entry, RULE_OVERRIDE_ENTRY);

        let text = String::from_utf8(
            read_zip_entry(&out, MANIFEST_ENTRY, "correct horse battery").unwrap(),
        )
        .unwrap();
        assert!(!text.contains("encryption="));
        let (ov_size, ov_sha) = hash_bytes(override_bytes);
        assert!(text.contains("rule_override_present=1\n"));
        assert!(text.contains(&format!("rule_override_size={ov_size}\n")));
        assert!(text.contains(&format!("rule_override_sha256={ov_sha}\n")));
        assert!(text.contains("rule_subscription_count=2\n"));
        let (sa_size, sa_sha) = hash_bytes(sub_a);
        let line_a =
            format!("rule_subscription=rules/subscriptions/{name_a}\t{sa_size}\t{sa_sha}\n");
        assert!(text.contains(&line_a), "{text}");
        assert!(
            text.find(&line_a).unwrap()
                < text.find(&format!("rules/subscriptions/{name_b}")).unwrap()
        );

        let parsed = verify_package(&out, Some("correct horse battery")).unwrap();
        assert_eq!(&parsed, m);
        let rules_out = dir.join("extracted-rules");
        extract_rules(&out, Some("correct horse battery"), &rules_out).unwrap();
        assert_eq!(
            fs::read(rules_out.join("auto_overrides.ini")).unwrap(),
            override_bytes
        );
        assert_eq!(
            fs::read(rules_out.join("subscriptions").join(&name_a)).unwrap(),
            sub_a
        );
        assert_eq!(
            fs::read(rules_out.join("subscriptions").join(&name_b)).unwrap(),
            sub_b
        );
        // 重新解析写出的 manifest 文本与原始清单等价
        let reparsed = parse_manifest(&text).unwrap();
        assert_eq!(&reparsed, m);

        // v4 明文：manifest 必写 encryption=none，无口令可验证/提取
        let out4 = dir.join("v4.rstar");
        let written4 = write_package(&db, &[], &input, &out4, None, 456).unwrap();
        assert_eq!(written4.manifest.version, PACKAGE_VERSION_RULES_PLAIN);
        assert!(!written4.manifest.encrypted);
        let text4 = String::from_utf8(read_zip_entry(&out4, MANIFEST_ENTRY, "").unwrap()).unwrap();
        assert!(text4.contains("version=4\nencryption=none\n"));
        let rules4 = dir.join("extracted-rules4");
        extract_rules(&out4, None, &rules4).unwrap();
        assert_eq!(
            fs::read(rules4.join("auto_overrides.ini")).unwrap(),
            override_bytes
        );

        // 无规则 v3：显式 present=0 / count=0，不写 size/sha
        let out_empty = dir.join("v3-empty.rstar");
        let we = write_package(
            &db,
            &[],
            &RuleInput::empty(),
            &out_empty,
            Some("correct horse battery"),
            789,
        )
        .unwrap();
        assert!(!we.manifest.rule_override_present());
        assert_eq!(we.manifest.rule_subscription_count(), 0);
        let te = String::from_utf8(
            read_zip_entry(&out_empty, MANIFEST_ENTRY, "correct horse battery").unwrap(),
        )
        .unwrap();
        assert!(te.contains("rule_override_present=0\n"));
        assert!(!te.contains("rule_override_size="));
        assert!(!te.contains("rule_override_sha256="));
        assert!(te.contains("rule_subscription_count=0\n"));
        let empty_out = dir.join("extracted-empty");
        extract_rules(&out_empty, Some("correct horse battery"), &empty_out).unwrap();
        assert!(!empty_out.join("auto_overrides.ini").exists());
        assert!(!empty_out.join("subscriptions").exists());
        let _ = fs::remove_dir_all(dir);
    }

    fn manifest_text_of(version: u32, body: &str) -> String {
        let sha = "0".repeat(64);
        let enc = if version == 2 || version == 4 {
            "encryption=none\n"
        } else {
            ""
        };
        format!(
            "rstar-backup\nversion={version}\n{enc}created_ms=1\ndb_entry=db.sqlite\n\
             db_size=1\ndb_sha256={sha}\nphoto_count=0\n{body}"
        )
    }

    #[test]
    fn parse_manifest_compat_strict_and_versions() {
        // v1/v2 宽松重复标量键，后者生效
        let v1 = format!(
            "rstar-backup\nversion=1\ncreated_ms=1\ncreated_ms=7\ndb_entry=db.sqlite\n\
             db_size=1\ndb_size=1\ndb_sha256={sha}\nphoto_count=0\nphoto_count=0\n",
            sha = "0".repeat(64)
        );
        let m1 = parse_manifest(&v1).unwrap();
        assert_eq!(m1.version, 1);
        assert!(m1.encrypted);
        assert_eq!(m1.created_ms, 7);
        assert!(!m1.has_rules_section());

        let v2 = manifest_text_of(2, "created_ms=9\n").replace("created_ms=1\n", "");
        let m2 = parse_manifest(&v2).unwrap();
        assert_eq!(m2.version, 2);
        assert!(!m2.encrypted);
        // v2 缺 encryption=none 拒绝
        let v2_missing = v2.replace("encryption=none\n", "");
        assert!(parse_manifest(&v2_missing).is_err());

        // v3/v4 严格：重复标量键拒绝
        for version in [3u32, 4] {
            let body = "rule_override_present=0\nrule_subscription_count=0\n".to_string();
            let ok = manifest_text_of(version, &body);
            let parsed = parse_manifest(&ok).unwrap();
            assert_eq!(parsed.version, version);
            assert_eq!(parsed.encrypted, version == 3);
            assert!(!parsed.rule_override_present());
            let dup = ok.replace("created_ms=1\n", "created_ms=1\ncreated_ms=2\n");
            let e = parse_manifest(&dup).unwrap_err().to_string();
            assert!(e.contains("rules_backup_entry_invalid"), "{e}");
            let dup_ver = if version == 3 {
                ok.replace(
                    "version=3
",
                    "version=3
version=3
",
                )
            } else {
                ok.replace(
                    "version=4
",
                    "version=4
version=4
",
                )
            };
            let e = parse_manifest(&dup_ver).unwrap_err().to_string();
            assert!(e.contains("rules_backup_entry_invalid"), "{e}");
        }
        // v3 不接受 encryption 键；v4 必填 encryption=none
        let v3_with_enc = manifest_text_of(
            3,
            "encryption=none\nrule_override_present=0\nrule_subscription_count=0\n",
        );
        let e = parse_manifest(&v3_with_enc).unwrap_err().to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");
        let v4_without_enc = format!(
            "rstar-backup\nversion=4\ncreated_ms=1\ndb_entry=db.sqlite\ndb_size=1\n\
             db_sha256={}\nphoto_count=0\nrule_override_present=0\nrule_subscription_count=0\n",
            "0".repeat(64)
        );
        let e = parse_manifest(&v4_without_enc).unwrap_err().to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");

        // v1/v2 拒绝规则键
        for version in [1u32, 2] {
            let text = manifest_text_of(version, "rule_override_present=0\n");
            let e = parse_manifest(&text).unwrap_err().to_string();
            assert!(e.contains("rules_backup_entry_invalid"), "{e}");
        }
        // 未知未来版本拒绝（旧 App 对 v3/v4 也按 >2 拒绝）
        let v5 = manifest_text_of(5, "");
        let e = parse_manifest(&v5).unwrap_err().to_string();
        assert!(e.contains("不支持的备份格式版本"), "{e}");

        // v3 缺失/冲突字段
        let base3 = |extra: &str| {
            format!(
                "rstar-backup\nversion=3\ncreated_ms=1\ndb_entry=db.sqlite\ndb_size=1\n\
                 db_sha256={}\nphoto_count=0\n{extra}",
                "0".repeat(64)
            )
        };
        let cases = [
            ("rule_subscription_count=0\n", "rule_override_present"),
            ("rule_override_present=0\n", "rule_subscription_count"),
            (
                "rule_override_present=2\nrule_subscription_count=0\n",
                "rules_backup_entry_invalid",
            ),
            (
                "rule_override_present=0\nrule_override_size=1\nrule_subscription_count=0\n",
                "rules_backup_entry_invalid",
            ),
            (
                "rule_override_present=1\nrule_subscription_count=0\n",
                "present=1",
            ),
            (
                "rule_override_present=1\nrule_override_size=1\nrule_override_sha256=0000000000000000000000000000000000000000000000000000000000000000\nrule_subscription_count=1\n",
                "count",
            ),
        ];
        for (extra, needle) in cases {
            let e = parse_manifest(&base3(extra)).unwrap_err().to_string();
            assert!(e.contains("rules_backup_entry_invalid"), "{extra}: {e}");
            let _ = needle;
        }
        // 超限：override >256 KiB
        let big_size = MAX_RULE_OVERRIDE_BYTES + 1;
        let extra = format!(
            "rule_override_present=1\nrule_override_size={big_size}\n\
             rule_override_sha256={}\nrule_subscription_count=0\n",
            "a".repeat(64)
        );
        let e = parse_manifest(&base3(&extra)).unwrap_err().to_string();
        assert!(e.contains("rules_backup_too_large"), "{e}");
        // 订阅数 > 64
        let extra = "rule_override_present=0\nrule_subscription_count=65\n";
        let e = parse_manifest(&base3(extra)).unwrap_err().to_string();
        assert!(e.contains("rules_backup_too_many"), "{e}");
        // 单个订阅 >2 MiB
        let extra = format!(
            "rule_override_present=0\nrule_subscription_count=1\n\
             rule_subscription=rules/subscriptions/{} \t1\t{}\n",
            sub_name('a'),
            "a".repeat(64)
        )
        .replace(" \t", "\t")
        .replace("\t1\t", &format!("\t{}\t", MAX_RULE_SUB_BYTES + 1));
        let e = parse_manifest(&base3(&extra)).unwrap_err().to_string();
        assert!(e.contains("rules_backup_too_large"), "{e}");
        // 规则总体积 >16 MiB：9 * 2 MiB
        let mut extra = String::from("rule_override_present=0\nrule_subscription_count=9\n");
        for i in 0..9 {
            let name = sub_name(char::from_digit(i, 16).unwrap());
            extra.push_str(&format!(
                "rule_subscription=rules/subscriptions/{name}\t{}\t{}\n",
                MAX_RULE_SUB_BYTES,
                "a".repeat(64)
            ));
        }
        let e = parse_manifest(&base3(&extra)).unwrap_err().to_string();
        assert!(e.contains("rules_backup_too_large"), "{e}");
        // 订阅条目名非法 / 重复
        let bad = format!(
            "rule_override_present=0\nrule_subscription_count=1\n\
             rule_subscription=rules/subscriptions/UNKNOWN.json\t1\t{}\n",
            "a".repeat(64)
        );
        let e = parse_manifest(&base3(&bad)).unwrap_err().to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");
        let dup = {
            let name = sub_name('a');
            let line = format!(
                "rule_subscription=rules/subscriptions/{name}\t1\t{}\n",
                "a".repeat(64)
            );
            format!("rule_override_present=0\nrule_subscription_count=2\n{line}{line}")
        };
        let e = parse_manifest(&base3(&dup)).unwrap_err().to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");
    }

    #[test]
    fn write_rule_limits_and_names() {
        let dir = temp_dir("rules-limits");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let out = dir.join("limit.rstar");
        let big_override = vec![b'x'; (MAX_RULE_OVERRIDE_BYTES + 1) as usize];
        let big_override_path = input_file(&dir, "rules/big_override.ini", &big_override);
        let e = write_package(
            &db,
            &[],
            &RuleInput {
                override_path: Some(big_override_path),
                subscriptions: Vec::new(),
            },
            &out,
            Some("correct horse battery"),
            1,
        )
        .unwrap_err()
        .to_string();
        assert!(e.contains("rules_backup_too_large"), "{e}");
        assert!(!out.exists());

        let big_sub = vec![b'y'; (MAX_RULE_SUB_BYTES + 1) as usize];
        let name = sub_name('a');
        let big_sub_path = input_file(&dir, "rules/big_sub.json", &big_sub);
        let e = write_package(
            &db,
            &[],
            &RuleInput {
                override_path: None,
                subscriptions: vec![RuleSubscriptionInput {
                    file_name: name.clone(),
                    path: big_sub_path,
                }],
            },
            &out,
            Some("correct horse battery"),
            2,
        )
        .unwrap_err()
        .to_string();
        assert!(e.contains("rules_backup_too_large"), "{e}");
        assert!(!out.exists());

        let many_names: Vec<String> = (0..MAX_RULE_SUBSCRIPTIONS + 1)
            .map(|i| format!("{:064x}.json", i))
            .collect();
        let small_path = input_file(&dir, "rules/small.json", b"{}");
        let many: Vec<RuleSubscriptionInput> = many_names
            .iter()
            .map(|n| RuleSubscriptionInput {
                file_name: n.clone(),
                path: small_path.clone(),
            })
            .collect();
        let e = write_package(
            &db,
            &[],
            &RuleInput {
                override_path: None,
                subscriptions: many,
            },
            &out,
            Some("correct horse battery"),
            3,
        )
        .unwrap_err()
        .to_string();
        assert!(e.contains("rules_backup_too_many"), "{e}");

        let dup_a_path = input_file(&dir, "rules/dup_a.json", b"a");
        let dup_b_path = input_file(&dir, "rules/dup_b.json", b"b");
        let dup = [
            RuleSubscriptionInput {
                file_name: name.clone(),
                path: dup_a_path,
            },
            RuleSubscriptionInput {
                file_name: name.clone(),
                path: dup_b_path,
            },
        ];
        let e = write_package(
            &db,
            &[],
            &RuleInput {
                override_path: None,
                subscriptions: dup.to_vec(),
            },
            &out,
            Some("correct horse battery"),
            4,
        )
        .unwrap_err()
        .to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");

        for bad in [
            format!("{}.json", "A".repeat(64)),
            format!("{}.json", "a".repeat(63)),
            format!("{}.json", "a".repeat(65)),
            format!("{}.JSON", "a".repeat(64)),
            "auto_overrides.ini".to_string(),
            "../x.json".to_string(),
        ] {
            let bad_input_path = input_file(&dir, "rules/bad.json", b"{}");
            let e = write_package(
                &db,
                &[],
                &RuleInput {
                    override_path: None,
                    subscriptions: vec![RuleSubscriptionInput {
                        file_name: bad.clone(),
                        path: bad_input_path,
                    }],
                },
                &out,
                Some("correct horse battery"),
                5,
            )
            .unwrap_err()
            .to_string();
            assert!(e.contains("rules_backup_entry_invalid"), "{bad}: {e}");
        }

        // 9 * 2 MiB 超 16 MiB 总上限
        let chunk = vec![b'z'; MAX_RULE_SUB_BYTES as usize];
        let chunk_path = input_file(&dir, "rules/chunk.json", &chunk);
        let total_names: Vec<String> = (0..9).map(|i| format!("{:064x}.json", i)).collect();
        let total_subs: Vec<RuleSubscriptionInput> = total_names
            .iter()
            .map(|n| RuleSubscriptionInput {
                file_name: n.clone(),
                path: chunk_path.clone(),
            })
            .collect();
        let e = write_package(
            &db,
            &[],
            &RuleInput {
                override_path: None,
                subscriptions: total_subs,
            },
            &out,
            Some("correct horse battery"),
            6,
        )
        .unwrap_err()
        .to_string();
        assert!(e.contains("rules_backup_too_large"), "{e}");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn verify_rejects_rule_tamper_missing_unknown_and_mixed() {
        let dir = temp_dir("rules-verify");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let ov = b"[meta]\nschema = 1\n";
        let (ov_size, ov_sha) = hash_bytes(ov);
        let good_line = format!(
            "rule_override_present=1\nrule_override_size={ov_size}\n\
             rule_override_sha256={ov_sha}\nrule_subscription_count=0\n"
        );
        let good = dir.join("good.rstar");
        plain_v4_zip(
            &good,
            &db,
            &good_line,
            &[(RULE_OVERRIDE_ENTRY, ov.to_vec(), false)],
        );
        let m = verify_package(&good, None).unwrap();
        assert_eq!(m.version, 4);
        assert!(m.rule_override_present());

        // 哈希不符 → rules_backup_corrupt
        let bad_hash_line = good_line.replace(&ov_sha, &"0".repeat(64));
        let bad_hash = dir.join("bad-hash.rstar");
        plain_v4_zip(
            &bad_hash,
            &db,
            &bad_hash_line,
            &[(RULE_OVERRIDE_ENTRY, ov.to_vec(), false)],
        );
        let e = verify_package(&bad_hash, None).unwrap_err().to_string();
        assert!(e.contains("rules_backup_corrupt"), "{e}");

        // 缺规则条目 → rules_backup_corrupt
        let missing = dir.join("missing.rstar");
        plain_v4_zip(&missing, &db, &good_line, &[]);
        let e = verify_package(&missing, None).unwrap_err().to_string();
        assert!(e.contains("rules_backup_corrupt"), "{e}");

        // ZIP 里多未知规则条目（即使 manifest 未声明）→ rules_backup_entry_invalid
        let unknown = dir.join("unknown.rstar");
        plain_v4_zip(
            &unknown,
            &db,
            &good_line,
            &[
                (RULE_OVERRIDE_ENTRY, ov.to_vec(), false),
                ("rules/evil.txt", b"x".to_vec(), false),
            ],
        );
        let e = verify_package(&unknown, None).unwrap_err().to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");

        // 规则条目被加密而 manifest 为明文 v4 → 混合加密拒绝
        let mixed = dir.join("mixed.rstar");
        plain_v4_zip(
            &mixed,
            &db,
            &good_line,
            &[(RULE_OVERRIDE_ENTRY, ov.to_vec(), true)],
        );
        let e = verify_package(&mixed, None).unwrap_err().to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");

        // v2 包夹带 rules/ 条目（manifest 未声明）→ rules_backup_entry_invalid
        let v2_manifest = manifest_text_of(2, "");
        let v2_extra = dir.join("v2-extra.rstar");
        {
            let db_bytes = fs::read(&db).unwrap();
            let (db_size, db_sha) = hash_bytes(&db_bytes);
            let text = v2_manifest
                .replace("db_size=1", &format!("db_size={db_size}"))
                .replace(&"0".repeat(64), &db_sha);
            let f = File::create(&v2_extra).unwrap();
            let mut w = ZipWriter::new(BufWriter::new(f));
            let plain =
                SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            w.start_file(MANIFEST_ENTRY, plain).unwrap();
            w.write_all(text.as_bytes()).unwrap();
            w.start_file(DB_ENTRY, plain).unwrap();
            w.write_all(&db_bytes).unwrap();
            w.start_file(RULE_OVERRIDE_ENTRY, plain).unwrap();
            w.write_all(ov).unwrap();
            w.finish().unwrap();
        }
        let e = verify_package(&v2_extra, None).unwrap_err().to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");

        // extract_rules 遇到已存在目标/符号链接暂存拒绝，而不是覆盖
        let out_dir = dir.join("existing");
        fs::create_dir_all(out_dir.join("auto_overrides.ini")).unwrap();
        let e = extract_rules(&good, None, &out_dir)
            .unwrap_err()
            .to_string();
        assert!(e.contains("rules_backup_entry_invalid"), "{e}");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn over_thousand_photos_roundtrip_from_paths() {
        let dir = temp_dir("over-1000");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let count = 1001usize;
        let input_dir = dir.join("photos-in");
        fs::create_dir_all(&input_dir).unwrap();
        let mut inputs = Vec::with_capacity(count);
        for i in 0..count {
            let path = input_dir.join(format!("{i}.bin"));
            fs::write(&path, (i as u32).to_le_bytes()).unwrap();
            inputs.push(PhotoInput {
                key: format!("book_1/img-{i}.bin"),
                path,
            });
        }
        let out = dir.join("many.rstar");
        let written = write_package(&db, &inputs, &RuleInput::empty(), &out, None, 1234).unwrap();
        assert_eq!(written.manifest.photos.len(), count);
        let manifest = verify_package(&out, None).unwrap();
        assert_eq!(manifest.photos.len(), count);
        let extracted = dir.join("extracted-photos");
        let photos = extract_photos(&out, None, &extracted).unwrap();
        assert_eq!(photos.len(), count);
        assert_eq!(
            fs::read(extracted.join("book_1/img-1000.bin")).unwrap(),
            1000u32.to_le_bytes()
        );
        assert_eq!(
            fs::read(extracted.join("book_1/img-0.bin")).unwrap(),
            0u32.to_le_bytes()
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn legacy_v3_v4_manifest_txt_first_remains_readable() {
        let dir = temp_dir("legacy-manifest");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let db_bytes = fs::read(&db).unwrap();
        let (db_size, db_sha) = hash_bytes(&db_bytes);
        let pw = "correct horse battery";
        for (version, encrypted) in [(3u32, true), (4u32, false)] {
            let enc = if encrypted { "" } else { "encryption=none\n" };
            let text = format!(
                "rstar-backup\nversion={version}\n{enc}created_ms=1\ndb_entry=db.sqlite\n\
                 db_size={db_size}\ndb_sha256={db_sha}\nphoto_count=0\n\
                 rule_override_present=0\nrule_subscription_count=0\n"
            );
            let out = dir.join(format!("legacy-v{version}.rstar"));
            {
                let f = File::create(&out).unwrap();
                let mut w = ZipWriter::new(BufWriter::new(f));
                let opts = SimpleFileOptions::default()
                    .compression_method(CompressionMethod::Deflated)
                    .with_aes_encryption(AesMode::Aes256, pw);
                if encrypted {
                    w.start_file(LEGACY_MANIFEST_ENTRY, opts).unwrap();
                    w.write_all(text.as_bytes()).unwrap();
                    w.start_file(DB_ENTRY, opts).unwrap();
                } else {
                    let plain = SimpleFileOptions::default()
                        .compression_method(CompressionMethod::Deflated);
                    w.start_file(LEGACY_MANIFEST_ENTRY, plain).unwrap();
                    w.write_all(text.as_bytes()).unwrap();
                    w.start_file(DB_ENTRY, plain).unwrap();
                }
                w.write_all(&db_bytes).unwrap();
                w.finish().unwrap();
            }
            let manifest = verify_package(&out, encrypted.then_some(pw)).unwrap();
            assert_eq!(manifest.version, version);
            assert_eq!(manifest.encrypted, encrypted);
            let extracted = dir.join(format!("legacy-extracted-v{version}.db"));
            extract_database(&out, encrypted.then_some(pw), &extracted).unwrap();
            assert!(extracted.is_file());
        }
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn rejects_domain_limits_without_truncating() {
        let dir = temp_dir("limits");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let out = dir.join("limit.rstar");

        let too_many: Vec<PhotoInput> = (0..=MAX_PHOTOS)
            .map(|i| PhotoInput {
                key: format!("key-{i}"),
                path: std::env::temp_dir().join("unused-photo"),
            })
            .collect();
        let e = write_package(&db, &too_many, &RuleInput::empty(), &out, None, 1)
            .unwrap_err()
            .to_string();
        assert!(e.contains(ERR_TOO_MANY_PHOTOS), "{e}");
        assert!(!out.exists());

        let huge = dir.join("huge.bin");
        {
            let f = File::create(&huge).unwrap();
            f.set_len(MAX_PHOTO_BYTES + 1).unwrap();
        }
        let huge_input = [PhotoInput {
            key: "huge".to_string(),
            path: huge,
        }];
        let e = write_package(&db, &huge_input, &RuleInput::empty(), &out, None, 2)
            .unwrap_err()
            .to_string();
        assert!(e.contains(ERR_PHOTO_TOO_LARGE), "{e}");
        assert!(!out.exists());

        validate_db_size(MAX_DB_BYTES).unwrap();
        let e = validate_db_size(MAX_DB_BYTES + 1).unwrap_err().to_string();
        assert!(e.contains(ERR_DB_TOO_LARGE), "{e}");
        let base = manifest_text_of(4, "rule_override_present=0\nrule_subscription_count=0\n");
        let oversized_db = base.replace("db_size=1", &format!("db_size={}", MAX_DB_BYTES + 1));
        let e = parse_manifest(&oversized_db).unwrap_err().to_string();
        assert!(e.contains(ERR_DB_TOO_LARGE), "{e}");
        let too_many_manifest =
            base.replace("photo_count=0", &format!("photo_count={}", MAX_PHOTOS + 1));
        let e = parse_manifest(&too_many_manifest).unwrap_err().to_string();
        assert!(e.contains(ERR_TOO_MANY_PHOTOS), "{e}");

        let too_many_entries = dir.join("too-many-entries.rstar");
        {
            let f = File::create(&too_many_entries).unwrap();
            let mut w = ZipWriter::new(BufWriter::new(f));
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            for i in 0..=MAX_PACKAGE_ENTRIES {
                w.start_file(format!("x/{i}"), opts).unwrap();
            }
            w.finish().unwrap();
        }
        let e = verify_package(&too_many_entries, None)
            .unwrap_err()
            .to_string();
        assert!(e.contains(ERR_TOO_MANY_ENTRIES), "{e}");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn rejects_compression_ratio_bomb() {
        let dir = temp_dir("ratio");
        let out = dir.join("bomb.rstar");
        let zeros = vec![0u8; 300 * 1024];
        let (size, sha) = hash_bytes(&zeros);
        let manifest = format!(
            "rstar-backup\nversion=4\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size={size}\ndb_sha256={sha}\nphoto_count=0\n\
             rule_override_present=0\nrule_subscription_count=0\n"
        );
        {
            let f = File::create(&out).unwrap();
            let mut w = ZipWriter::new(BufWriter::new(f));
            let plain =
                SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            w.start_file(MANIFEST_ENTRY, plain).unwrap();
            w.write_all(manifest.as_bytes()).unwrap();
            w.start_file(DB_ENTRY, plain).unwrap();
            w.write_all(&zeros).unwrap();
            w.finish().unwrap();
        }
        let e = verify_package(&out, None).unwrap_err().to_string();
        assert!(e.contains(ERR_COMPRESSION_RATIO), "{e}");
        let target = dir.join("bomb.db");
        assert!(extract_database(&out, None, &target).is_err());
        assert!(!target.exists());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn estimate_package_size_is_conservative_and_rejects_limits() {
        let dir = temp_dir("estimate");
        let photos = admin_photos(&dir);
        let estimate = estimate_package_size(1_000_000, &photos, &RuleInput::empty()).unwrap();
        assert_eq!(estimate.db_bytes, 1_000_000);
        assert_eq!(estimate.photo_count, 2);
        assert!(estimate.photo_bytes > 0);
        assert_eq!(estimate.scratch_bytes, 2_000_000);
        assert!(estimate.estimated_package_bytes >= 1_000_000 + estimate.photo_bytes);
        assert_eq!(
            estimate.required_free_bytes,
            estimate.estimated_package_bytes + estimate.scratch_bytes + FREE_SPACE_MARGIN_BYTES
        );
        let e = estimate_package_size(MAX_DB_BYTES + 1, &photos, &RuleInput::empty())
            .unwrap_err()
            .to_string();
        assert!(e.contains(ERR_DB_TOO_LARGE), "{e}");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn write_package_refuses_existing_output_without_touching_it() {
        let dir = temp_dir("no-overwrite");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let out = dir.join("existing.rstar");
        write_package(&db, &[], &RuleInput::empty(), &out, None, 1).unwrap();
        let before = fs::read(&out).unwrap();
        assert!(!before.is_empty(), "发布成功应得到非空包");
        verify_package(&out, None).unwrap();
        assert!(
            hidden_work_leftovers(&dir).is_empty(),
            "发布成功后 Scratch 应清理干净"
        );
        let e = write_package(&db, &[], &RuleInput::empty(), &out, None, 2)
            .unwrap_err()
            .to_string();
        assert!(e.contains("目标备份文件已存在"), "{e}");
        assert_eq!(fs::read(&out).unwrap(), before);
        assert!(
            hidden_work_leftovers(&dir).is_empty(),
            "拒绝覆盖不得留下占位或临时文件"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn write_package_rejects_abnormal_compression_ratio_before_publishing() {
        let dir = temp_dir("write-ratio");
        let db = dir.join("source.db");
        synthetic_db(&db);
        let zeros = dir.join("zeros.bin");
        fs::write(&zeros, vec![0u8; 300 * 1024]).unwrap();
        let photos = [PhotoInput {
            key: "zeros".to_string(),
            path: zeros,
        }];
        let out = dir.join("out.rstar");
        let e = write_package(&db, &photos, &RuleInput::empty(), &out, None, 1)
            .unwrap_err()
            .to_string();
        assert!(e.contains(ERR_COMPRESSION_RATIO), "{e}");
        assert!(!out.exists());
        assert!(
            hidden_work_leftovers(&dir).is_empty(),
            "失败路径不得留下占位或临时目录"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn publish_new_file_uses_exclusive_placeholder_and_cleans_up_on_failure() {
        let dir = temp_dir("publish");
        let tmp = dir.join("source.tmp");
        fs::write(&tmp, b"package-bytes").unwrap();
        let out = dir.join("ok.rstar");
        publish_new_file(&tmp, &out).unwrap();
        assert_eq!(fs::read(&out).unwrap(), b"package-bytes");
        assert!(!tmp.exists(), "发布后临时文件已移走");
        assert!(hidden_work_leftovers(&dir).is_empty());

        // 目标已存在：create_new 占位失败，不覆盖既有内容。
        let existing = dir.join("existing.rstar");
        fs::write(&existing, b"original").unwrap();
        let tmp2 = dir.join("source2.tmp");
        fs::write(&tmp2, b"new").unwrap();
        let e = publish_new_file(&tmp2, &existing).unwrap_err().to_string();
        assert!(e.contains("目标备份文件已存在"), "{e}");
        assert_eq!(fs::read(&existing).unwrap(), b"original");
        assert!(tmp2.exists(), "临时文件由 Scratch 管理，不在发布助手内删除");

        // 占位已创建但 rename 失败：必须撤掉占位，不留空文件。
        let missing_tmp = dir.join("missing.tmp");
        let out2 = dir.join("failed.rstar");
        assert!(publish_new_file(&missing_tmp, &out2).is_err());
        assert!(!out2.exists(), "rename 失败必须清理占位");
        assert!(hidden_work_leftovers(&dir).is_empty());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn safe_photo_key_rejects_prefix_colon_and_non_normal_segments() {
        for bad in [
            "",
            "book_1/C:evil.txt",
            "C:evil.txt",
            "C:/evil.txt",
            "book_1/..",
            "book_1/../x",
            "/abs/a.jpg",
            "book_1\\a.jpg",
            "book_1/",
            "book_1//a.jpg",
            "book_1/.",
            "book_1/a\nb.jpg",
            "book_1/a:b.jpg",
        ] {
            assert!(safe_photo_key(bad).is_err(), "照片键应被拒绝：{bad:?}");
        }
        assert_eq!(
            safe_photo_key("book_1/a.jpg").unwrap(),
            PathBuf::from("book_1").join("a.jpg")
        );
        assert_eq!(
            safe_photo_key("book_1/头像 1.png").unwrap(),
            PathBuf::from("book_1").join("头像 1.png")
        );
        assert_eq!(safe_photo_key("a.jpg").unwrap(), PathBuf::from("a.jpg"));
    }

    #[test]
    fn limits_accept_exact_boundaries_and_reject_over_limit() {
        let dir = temp_dir("boundaries");
        let small = dir.join("small.bin");
        fs::write(&small, b"x").unwrap();
        let at_max_photos: Vec<PhotoInput> = (0..MAX_PHOTOS)
            .map(|i| PhotoInput {
                key: format!("p-{i}"),
                path: small.clone(),
            })
            .collect();
        let sizes = validate_photos(&at_max_photos).unwrap();
        assert_eq!(sizes.len(), MAX_PHOTOS);
        let mut over_photos = at_max_photos.clone();
        over_photos.push(PhotoInput {
            key: "p-over".to_string(),
            path: small.clone(),
        });
        let e = validate_photos(&over_photos).unwrap_err().to_string();
        assert!(e.contains(ERR_TOO_MANY_PHOTOS), "{e}");

        let at_max_photo = dir.join("at-max.bin");
        {
            let f = File::create(&at_max_photo).unwrap();
            f.set_len(MAX_PHOTO_BYTES).unwrap();
        }
        let at_max = [PhotoInput {
            key: "max".to_string(),
            path: at_max_photo,
        }];
        assert_eq!(validate_photos(&at_max).unwrap(), vec![MAX_PHOTO_BYTES]);
        let over_max = dir.join("over-max.bin");
        {
            let f = File::create(&over_max).unwrap();
            f.set_len(MAX_PHOTO_BYTES + 1).unwrap();
        }
        let over = [PhotoInput {
            key: "over".to_string(),
            path: over_max,
        }];
        let e = validate_photos(&over).unwrap_err().to_string();
        assert!(e.contains(ERR_PHOTO_TOO_LARGE), "{e}");

        validate_db_size(MAX_DB_BYTES).unwrap();
        let e = validate_db_size(MAX_DB_BYTES + 1).unwrap_err().to_string();
        assert!(e.contains(ERR_DB_TOO_LARGE), "{e}");

        let sha = "a".repeat(64);
        let at_db_photo_max = format!(
            "rstar-backup\nversion=4\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size={MAX_DB_BYTES}\ndb_sha256={sha}\nphoto_count=1\n\
             photo=photos/00000000.bin\t{MAX_PHOTO_BYTES}\t{sha}\tk\n\
             rule_override_present=0\nrule_subscription_count=0\n"
        );
        let parsed = parse_manifest(&at_db_photo_max).unwrap();
        assert_eq!(parsed.db_size, MAX_DB_BYTES);
        assert_eq!(parsed.photos[0].size, MAX_PHOTO_BYTES);

        let override_max = format!(
            "rstar-backup\nversion=4\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size=1\ndb_sha256={sha}\nphoto_count=0\nrule_override_present=1\n\
             rule_override_size={MAX_RULE_OVERRIDE_BYTES}\nrule_override_sha256={sha}\n\
             rule_subscription_count=0\n"
        );
        assert_eq!(
            parse_manifest(&override_max)
                .unwrap()
                .rule_override
                .unwrap()
                .size,
            MAX_RULE_OVERRIDE_BYTES
        );

        let mut eight_subs = format!(
            "rstar-backup\nversion=4\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size=1\ndb_sha256={sha}\nphoto_count=0\nrule_override_present=0\n\
             rule_subscription_count=8\n"
        );
        for i in 0..8u128 {
            eight_subs.push_str(&format!(
                "rule_subscription=rules/subscriptions/{i:064x}.json\t{MAX_RULE_SUB_BYTES}\t{sha}\n"
            ));
        }
        let parsed = parse_manifest(&eight_subs).unwrap();
        assert_eq!(parsed.rule_subscriptions.len(), 8);
        assert_eq!(
            parsed
                .rule_subscriptions
                .iter()
                .map(|s| s.size)
                .sum::<u64>(),
            MAX_RULES_TOTAL_BYTES
        );

        let mut sixty_four = format!(
            "rstar-backup\nversion=4\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size=1\ndb_sha256={sha}\nphoto_count=0\nrule_override_present=0\n\
             rule_subscription_count={MAX_RULE_SUBSCRIPTIONS}\n"
        );
        for i in 0..MAX_RULE_SUBSCRIPTIONS {
            sixty_four.push_str(&format!(
                "rule_subscription=rules/subscriptions/{i:064x}.json\t1\t{sha}\n"
            ));
        }
        assert_eq!(
            parse_manifest(&sixty_four)
                .unwrap()
                .rule_subscriptions
                .len(),
            MAX_RULE_SUBSCRIPTIONS
        );

        // 照片数恰为 20,000 的 manifest 可接受（20,002 条目未超 20,200）。
        let mut at_max_photos_manifest = format!(
            "rstar-backup\nversion=4\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size=1\ndb_sha256={sha}\nphoto_count={MAX_PHOTOS}\n"
        );
        for i in 0..MAX_PHOTOS {
            at_max_photos_manifest.push_str(&format!("photo=photos/{i:08}.bin\t1\t{sha}\tp-{i}\n"));
        }
        at_max_photos_manifest.push_str("rule_override_present=0\nrule_subscription_count=0\n");
        let parsed = parse_manifest(&at_max_photos_manifest).unwrap();
        assert_eq!(parsed.photos.len(), MAX_PHOTOS);
        let over_photos_manifest = at_max_photos_manifest
            .replace(
                &format!("photo_count={MAX_PHOTOS}"),
                &format!("photo_count={}", MAX_PHOTOS + 1),
            )
            .replace(
                "rule_override_present=0",
                &format!(
                    "photo=photos/{MAX_PHOTOS:08}.bin\t1\t{sha}\tp-over\nrule_override_present=0"
                ),
            );
        let e = parse_manifest(&over_photos_manifest)
            .unwrap_err()
            .to_string();
        assert!(e.contains(ERR_TOO_MANY_PHOTOS), "{e}");

        // manifest 恰为 8 MiB 可接受（v2 宽松重复标量键填充），多一行即拒绝。
        let v2_header = format!(
            "rstar-backup\nversion=2\nencryption=none\ncreated_ms=1\ndb_entry=db.sqlite\n\
             db_size=1\ndb_sha256={sha}\nphoto_count=0\n"
        );
        let target = MAX_MANIFEST_BYTES as usize;
        let pad = target - v2_header.len();
        let line = "created_ms=1\n";
        let repeats = (pad - 13) / line.len();
        let tail_len = pad - repeats * line.len();
        assert!((13..=25).contains(&tail_len));
        let digits = tail_len - "created_ms=".len() - 1;
        let mut at_manifest_max = String::with_capacity(target);
        at_manifest_max.push_str(&v2_header);
        for _ in 0..repeats {
            at_manifest_max.push_str(line);
        }
        at_manifest_max.push_str("created_ms=");
        at_manifest_max.push_str(&"1".repeat(digits));
        at_manifest_max.push('\n');
        assert_eq!(at_manifest_max.len() as u64, MAX_MANIFEST_BYTES);
        let parsed = parse_manifest(&at_manifest_max).unwrap();
        assert_eq!(
            parsed.created_ms,
            "1".repeat(digits).parse::<i64>().unwrap()
        );
        let mut over_manifest = at_manifest_max.clone();
        over_manifest.push_str(line);
        let e = parse_manifest(&over_manifest).unwrap_err().to_string();
        assert!(e.contains(ERR_MANIFEST_TOO_LARGE), "{e}");

        // ZIP 条目数恰为 20,200 时入口放行（只因缺 manifest 失败）；20,201 报条目超限。
        let at_entries = dir.join("at-max-entries.rstar");
        {
            let f = File::create(&at_entries).unwrap();
            let mut w = ZipWriter::new(BufWriter::new(f));
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            for i in 0..MAX_PACKAGE_ENTRIES {
                w.start_file(format!("x/{i}"), opts).unwrap();
            }
            w.finish().unwrap();
        }
        let e = verify_package(&at_entries, None).unwrap_err().to_string();
        assert!(e.contains("缺少 manifest 条目"), "{e}");
        assert!(!e.contains(ERR_TOO_MANY_ENTRIES), "{e}");
        let over_entries = dir.join("over-max-entries.rstar");
        {
            let f = File::create(&over_entries).unwrap();
            let mut w = ZipWriter::new(BufWriter::new(f));
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            for i in 0..=MAX_PACKAGE_ENTRIES {
                w.start_file(format!("x/{i}"), opts).unwrap();
            }
            w.finish().unwrap();
        }
        let e = verify_package(&over_entries, None).unwrap_err().to_string();
        assert!(e.contains(ERR_TOO_MANY_ENTRIES), "{e}");
        let _ = fs::remove_dir_all(&dir);
    }
}
