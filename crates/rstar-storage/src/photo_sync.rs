//! 云盘照片增量备份（批次 1）：键解析/规范化、引用统计、快照扫描、meta 生成、
//! db-epoch 与显式删除操作日志。
//!
//! 删除只来自用户明确操作（解绑图片、回收站彻底删除、未来删除本地照片文件），
//! 由桥接层在事务提交后调用 [`append_delete_ops`] 追加到 `delete-ops.jsonl`。
//!
//! **禁止**在本模块或任何调用方用「扫描差异」生成墓碑：恢复旧账本、索引丢失、
//! 换机后，本地文件与索引天然不一致；若按差异推断删除，会把云端仍被其他账本或
//! 旧账本引用的照片批量误删。扫描只负责引用计数、缺失与提示，删除必须能追溯到
//! 一次显式操作。

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};

use crate::StorageError;

/// 同步状态目录名（位于应用 support 目录，与 `ledger.db` 同级）。
pub const PHOTO_SYNC_DIR: &str = "rstar-photo-sync";
/// db-epoch 文件名。
pub const DB_EPOCH_FILE: &str = "db-epoch.json";
/// 显式删除操作日志文件名。
pub const DELETE_OPS_FILE: &str = "delete-ops.jsonl";
/// 历史 `img_json` 里可能带的光照片根前缀。
pub const PHOTO_ROOT_PREFIX: &str = "rstar-photos/";
/// 单个照片键的最大字符数（与云端路径限制留余量）。
const MAX_KEY_CHARS: usize = 256;
/// 照片代文件名。
const CURRENT_FILE: &str = "CURRENT";

/// 同进程内 op_id 的单调序号（避免同一毫秒内相同键生成重复 id）。
static OP_SEQ: AtomicU64 = AtomicU64::new(0);
/// 串行化同进程内 `CURRENT` 检查、建代与发布；应用单进程，无需跨进程文件锁。
static CURRENT_PUBLISH_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
/// `CURRENT` 原子发布临时文件的进程内序号。
static CURRENT_TMP_SEQ: AtomicU64 = AtomicU64::new(0);
/// 空 `CURRENT` 视为旧版本/崩溃残留并可回收的最小年龄（毫秒）。
const EMPTY_CURRENT_STALE_MS: u64 = 1_000;

/// 显式删除来源。新增来源必须同步 ADR-0068 与 Dart 侧白名单。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeleteSource {
    /// 从账单解绑图片（`img_json` 中移除）。
    Unbind,
    /// 回收站彻底删除明细。
    Purge,
    /// 删除本地照片文件（未来入口）。
    FileDelete,
}

impl DeleteSource {
    /// 日志中的稳定字面量。
    pub fn as_str(self) -> &'static str {
        match self {
            DeleteSource::Unbind => "unbind",
            DeleteSource::Purge => "purge",
            DeleteSource::FileDelete => "file_delete",
        }
    }
}

/// 一条待追加的显式删除操作。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeleteOp {
    /// 规范化后的照片键（`book_1/x.jpg`）。
    pub key: String,
    /// 删除前的哈希（未知 = None；批次 1 不计算旧哈希）。
    pub sha256: Option<String>,
    /// 删除发生的毫秒 UTC。
    pub deleted_ms: i64,
    /// 操作来源。
    pub source: DeleteSource,
    /// 关联明细 id（0 = 非明细入口）。
    pub detail_id: i64,
}

/// 一张被账本引用的照片。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoRef {
    /// 规范化键（`book_<id>/<name>`）。
    pub key: String,
    /// 引用次数（含 `deleted=1` 的行）。
    pub ref_count: i64,
    /// 当前代下的预期绝对路径；无 `CURRENT` 时为空串。
    pub path: String,
    /// 文件 SHA-256；缺失时为空串。
    pub sha256: String,
    /// 文件字节数；缺失时 0。
    pub size: i64,
    /// 文件修改时间（毫秒 UTC）；缺失时 0。
    pub mtime_ms: i64,
    /// 本地文件是否缺失。
    pub missing: bool,
}

/// 一次快照扫描结果。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PhotoScan {
    /// 按键排序的照片列表。
    pub photos: Vec<PhotoRef>,
    /// 历史绝对路径（不参与上传/删除，仅供诊断）。
    pub legacy_absolute: Vec<String>,
    /// 只对排序后的 key 集合求的 SHA-256。
    pub key_set_sha256: String,
    /// 当前照片代名；无 `CURRENT`/非法时为空串。
    pub generation: String,
}

/// 由快照生成的账本 meta。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerMeta {
    /// meta 文件路径。
    pub path: PathBuf,
    /// 快照文件名。
    pub ledger_name: String,
    /// 快照文件 SHA-256。
    pub ledger_sha256: String,
    /// meta 生成时间（毫秒 UTC）。
    pub created_ms: i64,
    /// 快照 schema 版本。
    pub schema_version: i64,
    /// 未删明细笔数。
    pub detail_count: i64,
    /// 未删明细金额合计（分）。
    pub amount_sum_cents: i64,
    /// 快照对应的照片 manifest 版本。
    pub photo_manifest_version: i64,
    /// 只对排序键集合求的哈希。
    pub photo_key_set_sha256: String,
    /// 被引用的不同照片数。
    pub photo_count: i64,
    /// 快照引用但本地缺失的键。
    pub missing_photo_keys: Vec<String>,
}

/// 读到的 db-epoch（Dart 同步侧使用同一文件）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DbEpoch {
    /// 单调递增的换库代数。
    pub epoch: i64,
    /// 该代写入时间（毫秒 UTC）。
    pub at_ms: i64,
}

/// 键规范化结果。
#[derive(Debug, PartialEq, Eq)]
enum Normalized {
    /// 可上传/可删除的相对键。
    Key(String),
    /// 历史绝对路径：只记录，不参与同步。
    Legacy(String),
    /// 非法或空键：丢弃。
    Invalid,
}

/// 解析 `img_json`（`{"s":["path", ...]}`）中的原始路径串。
///
/// 与 `api::photo_count_of` 同语义：从第一个 `[` 起做转义/深度扫描，字符串里的
/// `]` 不会截断；只反转义 `\"` 与 `\\`，其余反斜杠序列原样保留。跳过空串。
pub fn parse_photo_refs(img_json: Option<&str>) -> Vec<String> {
    let Some(text) = img_json else {
        return Vec::new();
    };
    let Some(start) = text.find('[') else {
        return Vec::new();
    };
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let mut current: Vec<u8> = Vec::new();
    let mut in_string = false;
    let mut escaped = false;
    for &b in bytes.iter().skip(start) {
        if in_string {
            if escaped {
                match b {
                    b'"' | b'\\' => current.push(b),
                    _ => {
                        current.push(b'\\');
                        current.push(b);
                    }
                }
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
                if !current.is_empty() {
                    out.push(String::from_utf8_lossy(&current).into_owned());
                }
                current.clear();
            } else {
                current.push(b);
            }
            continue;
        }
        match b {
            b'"' => {
                in_string = true;
                current.clear();
            }
            b']' => break,
            _ => {}
        }
    }
    out
}

/// 规范化一个原始引用：剥 `rstar-photos/` 前缀，拒绝绝对路径、`..`、反斜杠、
/// 控制字符、空段与超长键；绝对路径单独作为 legacy 记录。
fn normalize_ref(raw: &str) -> Normalized {
    if raw.is_empty() {
        return Normalized::Invalid;
    }
    // Unix 绝对路径与 Windows 盘符路径都只做 legacy 记录。
    if raw.starts_with('/') || (raw.len() >= 2 && raw.as_bytes()[1] == b':') {
        return Normalized::Legacy(raw.to_string());
    }
    let key = raw.strip_prefix(PHOTO_ROOT_PREFIX).unwrap_or(raw);
    if key.is_empty() || key.chars().count() > MAX_KEY_CHARS {
        return Normalized::Invalid;
    }
    if key.contains('\\') || key.chars().any(char::is_control) {
        return Normalized::Invalid;
    }
    if key.starts_with('/') || key.ends_with('/') {
        return Normalized::Invalid;
    }
    for segment in key.split('/') {
        if segment.is_empty() || segment == "." || segment == ".." {
            return Normalized::Invalid;
        }
    }
    Normalized::Key(key.to_string())
}

/// 把一个 `img_json` 解析成规范化键集合（去重；不含 legacy/非法项）。
pub fn keys_in_img_json(img_json: Option<&str>) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for raw in parse_photo_refs(img_json) {
        if let Normalized::Key(key) = normalize_ref(&raw) {
            out.insert(key);
        }
    }
    out
}

/// 全表（含 `deleted=1`）照片引用计数。
///
/// 软删/回收站行保留 `img_json`，必须计入引用：照片只有在明细被彻底删除后
/// 才允许从云端移除。
pub fn referenced_keys(conn: &Connection) -> Result<BTreeMap<String, i64>, StorageError> {
    let (refs, _legacy) = collect_refs(conn)?;
    Ok(refs)
}

/// 本地 `.rstar` 备份的照片引用键集合：明细 `img_json` + 成员 `avatar_path`
/// （均含软删行）。
///
/// 只供本地 `.rstar` 采集；共享云端 `photos/` 的 [`scan_photo_refs`] 仍只按
/// 明细 `img_json` 扫描，保持 `rstar-photo-manifest/v1` 兼容。
pub fn backup_photo_keys(conn: &Connection) -> Result<BTreeSet<String>, StorageError> {
    let (refs, _legacy) = collect_all_refs(conn)?;
    Ok(refs.into_keys().collect())
}

fn collect_refs(
    conn: &Connection,
) -> Result<(BTreeMap<String, i64>, BTreeSet<String>), StorageError> {
    let mut stmt = conn.prepare("SELECT img_json FROM details WHERE img_json IS NOT NULL")?;
    let mut rows = stmt.query([])?;
    let mut refs: BTreeMap<String, i64> = BTreeMap::new();
    let mut legacy: BTreeSet<String> = BTreeSet::new();
    while let Some(row) = rows.next()? {
        let text: String = row.get(0)?;
        for raw in parse_photo_refs(Some(&text)) {
            match normalize_ref(&raw) {
                Normalized::Key(key) => {
                    *refs.entry(key).or_insert(0) += 1;
                }
                Normalized::Legacy(path) => {
                    legacy.insert(path);
                }
                Normalized::Invalid => {}
            }
        }
    }
    Ok((refs, legacy))
}

/// 全表（含 `deleted=1` 行）照片引用集合：明细 `img_json` + 成员 `avatar_path`。
///
/// 与 [`collect_refs`] 的区别是额外纳入成员头像；两者都计入软删行，因为回收站
/// 里的明细/成员恢复后仍会显示原图，文件不能在此时被当作孤儿清掉。
fn collect_all_refs(
    conn: &Connection,
) -> Result<(BTreeMap<String, i64>, BTreeSet<String>), StorageError> {
    let (mut refs, mut legacy) = collect_refs(conn)?;
    // 头像存的是单个路径串，不是 `img_json` 的数组形状，不能走 parse_photo_refs。
    let mut stmt = conn.prepare("SELECT avatar_path FROM members WHERE avatar_path IS NOT NULL")?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let text: String = row.get(0)?;
        let raw = text.trim();
        if raw.is_empty() {
            continue;
        }
        match normalize_ref(raw) {
            Normalized::Key(key) => {
                *refs.entry(key).or_insert(0) += 1;
            }
            Normalized::Legacy(path) => {
                legacy.insert(path);
            }
            Normalized::Invalid => {}
        }
    }
    Ok((refs, legacy))
}

/// 当前照片代下的 `photos/` 目录；没有可用 `CURRENT` 时为 None。
pub fn current_photos_dir(photo_root: &Path) -> Option<PathBuf> {
    current_generation(photo_root).map(|generation| photo_root.join(generation).join("photos"))
}

/// 候选库引用键在当前照片代里的缺失清单（按字典序）。
///
/// `details_only=true` 只看明细 `img_json`（`external_sync` 口径）；否则明细 +
/// 成员头像（`embedded` 口径）。缺失包括没有 `CURRENT`、文件不存在、不是普通
/// 文件或为符号链接；供 ledger 未选 photos 时零副作用拒绝/显式确认提示，不生成
/// 删除墓碑。
pub fn missing_current_generation_photo_keys(
    conn: &Connection,
    photo_root: &Path,
    details_only: bool,
) -> Result<Vec<String>, StorageError> {
    let keys: BTreeSet<String> = if details_only {
        referenced_keys(conn)?.into_keys().collect()
    } else {
        backup_photo_keys(conn)?
    };
    let Some(dir) = current_photos_dir(photo_root) else {
        return Ok(keys.into_iter().collect());
    };
    let mut missing = Vec::new();
    for key in keys {
        let rel = match crate::backup_package::safe_photo_key(&key) {
            Ok(rel) => rel,
            Err(_) => {
                missing.push(key);
                continue;
            }
        };
        let path = dir.join(&rel);
        let present = match std::fs::symlink_metadata(&path) {
            Ok(meta) => !meta.file_type().is_symlink() && meta.is_file(),
            Err(_) => false,
        };
        if !present {
            missing.push(key);
        }
    }
    Ok(missing)
}

/// 跨账本照片迁移的错误（bridge 按其变体映射为稳定 `TRANSFER_ERR:photo_*` 码）。
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum PhotoCopyError {
    /// 明细存在图片引用，但没有可用的当前照片代（`CURRENT` 缺失或代名非法）。
    #[error("当前照片代不存在或非法")]
    NoCurrentGeneration,
    /// 图片引用路径非法，或源路径不是常规文件（含符号链接/目录）。
    #[error("照片路径非法: {0}")]
    InvalidPath(String),
    /// 目标目录/文件读写失败。
    #[error("照片复制失败: {0}")]
    Io(String),
}

/// 把源账本的照片复制到目标账本的 `book_<target>/` 并重写 `img_json`。
///
/// 单次迁移内首次调用 [`Self::rewrite_img_json`] 时才要求 `CURRENT` 可解析：
/// 无照片的迁移不受 `CURRENT` 缺失影响。源文件缺失时跳过该引用（从结果中移除），
/// 其余照常复制；路径非法/符号链接则整体拒绝。目标文件按内容哈希幂等复用，
/// 同名不同内容生成 `stem_1.ext` 等后缀；[`Self::cleanup_created`] 只删本次新建的文件。
pub struct PhotoCopier {
    photos_dir: Option<PathBuf>,
    target_book_id: i64,
    /// 源引用身份 → 目标键（`None` = 源文件缺失被跳过）。
    copied: HashMap<String, Option<String>>,
    created_files: Vec<PathBuf>,
}

impl PhotoCopier {
    /// 以 `<photo_root>` 与目标账本构造复制器；`CURRENT` 缺失不在此报错。
    pub fn new(photo_root: &Path, target_book_id: i64) -> Result<Self, PhotoCopyError> {
        if target_book_id <= 0 {
            return Err(PhotoCopyError::InvalidPath("目标账本非法".into()));
        }
        Ok(Self {
            photos_dir: current_photos_dir(photo_root),
            target_book_id,
            copied: HashMap::new(),
            created_files: Vec::new(),
        })
    }

    /// 重写一条明细的 `img_json`，保持原有条目顺序与重复项。
    ///
    /// 无引用返回 `Ok(None)`；所有引用都因源文件缺失被跳过时也返回 `Ok(None)`。
    pub fn rewrite_img_json(
        &mut self,
        img_json: Option<&str>,
    ) -> Result<Option<String>, PhotoCopyError> {
        let raw_refs = parse_photo_refs(img_json);
        if raw_refs.is_empty() {
            return Ok(None);
        }
        let Some(photos_dir) = self.photos_dir.clone() else {
            return Err(PhotoCopyError::NoCurrentGeneration);
        };
        let mut out_keys: Vec<String> = Vec::with_capacity(raw_refs.len());
        for raw in raw_refs {
            let (source_path, base_name, identity) = match normalize_ref(&raw) {
                Normalized::Key(key) => {
                    let base = key.rsplit('/').next().unwrap_or(key.as_str());
                    if base.is_empty() || base == "." || base == ".." {
                        return Err(PhotoCopyError::InvalidPath(raw));
                    }
                    (photos_dir.join(&key), base.to_string(), format!("k:{key}"))
                }
                Normalized::Legacy(path) => {
                    validate_legacy_path(&path)?;
                    let base = path
                        .rsplit(['/', '\\'])
                        .next()
                        .unwrap_or(path.as_str())
                        .to_string();
                    if base.is_empty() || base == "." || base == ".." {
                        return Err(PhotoCopyError::InvalidPath(raw));
                    }
                    (PathBuf::from(&path), base, format!("l:{path}"))
                }
                Normalized::Invalid => return Err(PhotoCopyError::InvalidPath(raw)),
            };
            if let Some(cached) = self.copied.get(&identity).cloned() {
                if let Some(key) = cached {
                    out_keys.push(key);
                }
                continue;
            }
            if !source_exists_regular(&source_path)? {
                self.copied.insert(identity, None);
                continue;
            }
            let target_key = self.copy_to_target(&source_path, &base_name)?;
            self.copied.insert(identity, Some(target_key.clone()));
            out_keys.push(target_key);
        }
        if out_keys.is_empty() {
            return Ok(None);
        }
        let items = out_keys
            .iter()
            .map(|key| format!("\"{}\"", json_escape(key)))
            .collect::<Vec<_>>()
            .join(",");
        Ok(Some(format!("{{\"s\":[{items}]}}")))
    }

    /// 删除本次迁移新建的目标文件；复用的既有文件与源文件不动。
    pub fn cleanup_created(&mut self) {
        for path in self.created_files.drain(..) {
            let _ = std::fs::remove_file(path);
        }
        self.copied.clear();
    }

    fn copy_to_target(
        &mut self,
        source_path: &Path,
        base_name: &str,
    ) -> Result<String, PhotoCopyError> {
        let Some(photos_dir) = self.photos_dir.clone() else {
            return Err(PhotoCopyError::NoCurrentGeneration);
        };
        let target_dir = photos_dir.join(format!("book_{}", self.target_book_id));
        std::fs::create_dir_all(&target_dir).map_err(|e| {
            PhotoCopyError::Io(format!("创建照片目录失败 {}: {e}", target_dir.display()))
        })?;
        let base = sanitize_target_name(base_name);
        let source_hash = hash_file(source_path)
            .map_err(|e| PhotoCopyError::Io(format!("读取源图片失败: {e}")))?;
        let mut ordinal: usize = 0;
        loop {
            if ordinal > 10_000 {
                return Err(PhotoCopyError::Io("目标文件名冲突过多".into()));
            }
            let name = target_candidate_name(&base, ordinal);
            let path = target_dir.join(&name);
            match std::fs::symlink_metadata(&path) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    copy_new_file(source_path, &path)?;
                    self.created_files.push(path);
                    return Ok(format!("book_{}/{name}", self.target_book_id));
                }
                Ok(meta) if meta.file_type().is_file() => {
                    let existing_hash = hash_file(&path)
                        .map_err(|e| PhotoCopyError::Io(format!("读取目标图片失败: {e}")))?;
                    if existing_hash == source_hash {
                        return Ok(format!("book_{}/{name}", self.target_book_id));
                    }
                    ordinal += 1;
                }
                Ok(_) => {
                    ordinal += 1;
                }
                Err(e) => {
                    return Err(PhotoCopyError::Io(format!(
                        "检查目标图片失败 {}: {e}",
                        path.display()
                    )));
                }
            }
        }
    }
}

/// legacy 绝对路径的安全校验：拒绝控制字符与 `..` 路径段。
fn validate_legacy_path(path: &str) -> Result<(), PhotoCopyError> {
    if path.is_empty() || path.chars().any(char::is_control) {
        return Err(PhotoCopyError::InvalidPath(path.to_string()));
    }
    if path.split(['/', '\\']).any(|segment| segment == "..") {
        return Err(PhotoCopyError::InvalidPath(path.to_string()));
    }
    Ok(())
}

/// 源路径是否存在且为常规文件；不存在返回 `Ok(false)`（按缺失跳过），
/// 符号链接/目录返回 [`PhotoCopyError::InvalidPath`]。
fn source_exists_regular(path: &Path) -> Result<bool, PhotoCopyError> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_file() {
                Ok(true)
            } else {
                Err(PhotoCopyError::InvalidPath(path.display().to_string()))
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(PhotoCopyError::Io(format!(
            "检查源图片失败 {}: {e}",
            path.display()
        ))),
    }
}

/// 复制到新建文件（`create_new`）；半成品失败时立即删除。
fn copy_new_file(source_path: &Path, target_path: &Path) -> Result<(), PhotoCopyError> {
    let mut input =
        File::open(source_path).map_err(|e| PhotoCopyError::Io(format!("打开源图片失败: {e}")))?;
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(target_path)
        .map_err(|e| {
            PhotoCopyError::Io(format!("创建目标图片失败 {}: {e}", target_path.display()))
        })?;
    let copied = std::io::copy(&mut input, &mut output);
    let flushed = copied.and_then(|_| output.flush());
    if let Err(e) = flushed {
        drop(output);
        let _ = std::fs::remove_file(target_path);
        return Err(PhotoCopyError::Io(format!(
            "写入目标图片失败 {}: {e}",
            target_path.display()
        )));
    }
    Ok(())
}

/// 目标文件名安全字符集：Unicode 字母/数字、`-`、`_`、`.`；其余替换为 `_`。
///
/// 避免 `]`、反斜杠、引号、控制字符破坏 Dart 侧 `parsePhotoPaths` 的正则解析；
/// 首字符不许是 `.`（避免隐藏文件），并限制总长度。空结果回退为 `_`。
fn sanitize_target_name(raw: &str) -> String {
    let mut cleaned = String::with_capacity(raw.len());
    for c in raw.chars() {
        if c.is_alphanumeric() || matches!(c, '-' | '_' | '.') {
            cleaned.push(c);
        } else {
            cleaned.push('_');
        }
    }
    if cleaned.is_empty() {
        cleaned.push('_');
    }
    if cleaned.starts_with('.') {
        cleaned.replace_range(0..1, "_");
    }
    if cleaned.chars().count() <= 120 {
        return cleaned;
    }
    let (stem, ext) = match cleaned.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && e.chars().count() <= 16 => {
            (s.to_string(), format!(".{e}"))
        }
        _ => (cleaned.clone(), String::new()),
    };
    let max_stem = 120usize.saturating_sub(ext.chars().count()).max(1);
    let mut out: String = stem.chars().take(max_stem).collect();
    out.push_str(&ext);
    if out.starts_with('.') {
        out.replace_range(0..1, "_");
    }
    out
}

/// 冲突文件名：0 = `name`，n>0 = `stem_n.ext`。
fn target_candidate_name(base: &str, ordinal: usize) -> String {
    if ordinal == 0 {
        return base.to_string();
    }
    match base.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() => format!("{stem}_{ordinal}.{ext}"),
        _ => format!("{base}_{ordinal}"),
    }
}

/// 把文件绝对路径换算成相对 `base` 的键（`book_1/a.jpg`，分隔符统一为 `/`）。
fn key_for_file(path: &Path, base: &Path) -> String {
    let Ok(relative) = path.strip_prefix(base) else {
        return String::new();
    };
    relative
        .components()
        .filter_map(|component| match component {
            std::path::Component::Normal(part) => Some(part.to_string_lossy().into_owned()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("/")
}

/// 文件是否仍被引用：规范键命中，或历史绝对路径与文件完整路径相同。
///
/// 绝对路径只做完整路径比较，不按文件名猜测，避免把同名但未被引用的文件留下。
fn file_is_referenced(
    key: &str,
    path: &Path,
    refs: &BTreeMap<String, i64>,
    legacy: &BTreeSet<String>,
) -> bool {
    refs.contains_key(key) || legacy.iter().any(|raw| Path::new(raw) == path)
}

/// 递归删除目录下无引用的文件，并自底向上移除清空的目录。
///
/// 只处理普通文件（不跟随符号链接）；删除失败向上返回，目录非空时 `remove_dir`
/// 失败属预期，忽略。
fn prune_unreferenced_files(
    dir: &Path,
    base: &Path,
    refs: &BTreeMap<String, i64>,
    legacy: &BTreeSet<String>,
    removed: &mut usize,
) -> Result<(), StorageError> {
    let read = match std::fs::read_dir(dir) {
        Ok(read) => read,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    for entry in read {
        let entry = entry?;
        let file_type = entry.file_type()?;
        if file_type.is_dir() {
            prune_unreferenced_files(&entry.path(), base, refs, legacy, removed)?;
        } else if file_type.is_file() {
            let path = entry.path();
            let key = key_for_file(&path, base);
            if !file_is_referenced(&key, &path, refs, legacy) {
                std::fs::remove_file(&path)?;
                *removed += 1;
            }
        }
    }
    let _ = std::fs::remove_dir(dir);
    Ok(())
}

/// 删除某账本在当前照片代 `photos/book_<id>/` 下已无引用的文件，并移除空目录。
///
/// 必须在账本行及其明细**物理删除之后**调用：引用集合按当前库全表扫描
/// （明细 `img_json` + 成员 `avatar_path`，含软删行），仍被其它账本或回收站
/// 引用的文件会保留。没有可用 `CURRENT`/目录时不做任何事。返回删除文件数。
pub fn remove_unreferenced_book_photos(
    conn: &Connection,
    photo_root: &Path,
    book_id: i64,
) -> Result<usize, StorageError> {
    let Some(photos_dir) = current_photos_dir(photo_root) else {
        return Ok(0);
    };
    let dir = photos_dir.join(format!("book_{book_id}"));
    if !dir.is_dir() {
        return Ok(0);
    }
    let (refs, legacy) = collect_all_refs(conn)?;
    let mut removed = 0;
    prune_unreferenced_files(&dir, &photos_dir, &refs, &legacy, &mut removed)?;
    Ok(removed)
}

/// 列出当前照片代下所有无引用的照片文件（测试用；不接调度、不经 bridge 暴露）。
#[cfg(test)]
pub(crate) fn orphan_photo_files(
    conn: &Connection,
    photo_root: &Path,
) -> Result<Vec<PathBuf>, StorageError> {
    let Some(photos_dir) = current_photos_dir(photo_root) else {
        return Ok(Vec::new());
    };
    let (refs, legacy) = collect_all_refs(conn)?;
    let mut orphans = Vec::new();
    collect_orphan_files(&photos_dir, &photos_dir, &refs, &legacy, &mut orphans)?;
    orphans.sort();
    Ok(orphans)
}

#[cfg(test)]
fn collect_orphan_files(
    dir: &Path,
    base: &Path,
    refs: &BTreeMap<String, i64>,
    legacy: &BTreeSet<String>,
    orphans: &mut Vec<PathBuf>,
) -> Result<(), StorageError> {
    let read = match std::fs::read_dir(dir) {
        Ok(read) => read,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    for entry in read {
        let entry = entry?;
        let file_type = entry.file_type()?;
        if file_type.is_dir() {
            collect_orphan_files(&entry.path(), base, refs, legacy, orphans)?;
        } else if file_type.is_file() {
            let path = entry.path();
            let key = key_for_file(&path, base);
            if !file_is_referenced(&key, &path, refs, legacy) {
                orphans.push(path);
            }
        }
    }
    Ok(())
}

/// 当前照片代名（`CURRENT` 内容）；缺失或含路径分隔符时返回 None。
fn current_generation(photo_root: &Path) -> Option<String> {
    let text = std::fs::read_to_string(photo_root.join(CURRENT_FILE)).ok()?;
    let generation = text.trim();
    if generation.is_empty()
        || generation.len() > 128
        || generation == "."
        || generation == ".."
        || generation.contains('/')
        || generation.contains('\\')
        || !generation
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
    {
        return None;
    }
    Some(generation.to_string())
}

/// 严格照片代名：`gen-` 前缀、非空余部、仅 ASCII 字母数字/`-`/`_`、总长 ≤128。
///
/// 备份导出 `current_photos` 与面板确认写入共用这一口径；Dart 侧历史宽容正则
/// 允许的 `book_*`/含 `.` 代名不在此列，遇到时保留旧 `CURRENT` 不迁移。
pub fn is_strict_generation_name(generation: &str) -> bool {
    generation.len() > 4
        && generation.len() <= 128
        && generation.starts_with("gen-")
        && generation
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// 集中确保当前照片代目录：返回 `<photo_root>/<CURRENT>/photos` 绝对路径。
///
/// - `CURRENT` 存在且严格合法：复用它并确保 `photos` 目录存在；
/// - `CURRENT` 存在但非法：返回 `StorageError::Invalid` 且不覆盖旧 `CURRENT`/不动旧代；
/// - `CURRENT` 为空且超过残留阈值：清理后按缺失处理（恢复旧版本/崩溃留下的空文件）；
/// - `CURRENT` 缺失：在进程内发布锁保护下，以 `gen-<now_ms>` 为候选用 `create_dir`
///   独占建代目录，再把代名写入同目录临时文件 `sync_all` 后 `rename` 覆盖发布
///   `CURRENT`（Android SELinux 禁止应用对 app_data_file 建硬链接，因此不用
///   hard_link；rename 原子替换保证读者只会看到完整旧值/新值或不存在，不会看到
///   写了一半的内容）。并发输家只清理自己创建且未发布的空目录，随后回读赢家。
///
/// 面板确认写最终照片与备份导出共用这一入口，避免 Kotlin/Dart 各自维护代名规则。
pub fn ensure_current_photos_dir(photo_root: &Path, now_ms: i64) -> Result<PathBuf, StorageError> {
    std::fs::create_dir_all(photo_root)?;
    let _publish = CURRENT_PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some(generation) = settle_current_generation(photo_root)? {
        let photos = photo_root.join(&generation).join("photos");
        std::fs::create_dir_all(&photos)?;
        return Ok(photos);
    }
    let current_path = photo_root.join(CURRENT_FILE);
    if std::fs::symlink_metadata(&current_path).is_ok() {
        return Err(StorageError::Invalid("照片代名非法".into()));
    }
    let mut suffix = 0u32;
    let (owned, generation) = loop {
        let candidate = if suffix == 0 {
            format!("gen-{now_ms}")
        } else {
            format!("gen-{now_ms}-{suffix}")
        };
        match std::fs::create_dir(photo_root.join(&candidate)) {
            Ok(()) => break (photo_root.join(&candidate), candidate),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                suffix = suffix.saturating_add(1);
                if suffix > 10_000 {
                    return Err(StorageError::Invalid("无法创建照片代目录".into()));
                }
            }
            Err(error) => return Err(error.into()),
        }
    };
    // 只有独占 create_dir 成功后才走到这里；photos 目录若已存在仍在自己的代目录内。
    if let Err(error) = std::fs::create_dir(owned.join("photos")) {
        if error.kind() != std::io::ErrorKind::AlreadyExists {
            let _ = std::fs::remove_dir(owned.join("photos"));
            let _ = std::fs::remove_dir(&owned);
            return Err(error.into());
        }
    }
    let cleanup_owned = || {
        let _ = std::fs::remove_dir(owned.join("photos"));
        let _ = std::fs::remove_dir(&owned);
    };
    if let Err(error) = publish_current_generation(&current_path, &generation) {
        cleanup_owned();
        return Err(error);
    }
    Ok(owned.join("photos"))
}

/// 原子发布 `CURRENT`：同目录独占临时文件写完整代名并 fsync，随后 rename 覆盖。
///
/// 调用方须持有 [`CURRENT_PUBLISH_LOCK`]；rename 与 hard_link 无关，Android
/// SELinux 允许。失败清理临时文件，不动旧 `CURRENT`。
fn publish_current_generation(current_path: &Path, generation: &str) -> Result<(), StorageError> {
    let dir = current_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("CURRENT 路径缺少父目录".into()))?;
    let mut seq = CURRENT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = loop {
        let candidate = dir.join(format!(".CURRENT.{}-{seq}.tmp", std::process::id()));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidate)
        {
            Ok(mut file) => {
                let write_result = file
                    .write_all(generation.as_bytes())
                    .and_then(|_| file.sync_all());
                drop(file);
                if let Err(error) = write_result {
                    let _ = std::fs::remove_file(&candidate);
                    return Err(error.into());
                }
                break candidate;
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                seq = seq.saturating_add(1);
                if seq > 16 {
                    return Err(error.into());
                }
            }
            Err(error) => return Err(error.into()),
        }
    };
    if let Err(error) = std::fs::rename(&tmp, current_path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(error.into());
    }
    Ok(())
}

/// 读取严格合法代名；`CURRENT` 为空时短暂重试，超过残留阈值则清理旧空文件。
///
/// 新发布走临时文件 + rename，读者不会看到空内容；重试与清理仅兼容旧版本或
/// 崩溃残留的空 `CURRENT`。非空但非法的内容保持原样并返回 `None`，不覆盖。
fn settle_current_generation(photo_root: &Path) -> Result<Option<String>, StorageError> {
    let path = photo_root.join(CURRENT_FILE);
    for attempt in 0..20 {
        match std::fs::read_to_string(&path) {
            Ok(text) => {
                let generation = text.trim();
                if is_strict_generation_name(generation) {
                    return Ok(Some(generation.to_string()));
                }
                if !generation.is_empty() {
                    return Ok(None);
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error.into()),
        }
        if attempt < 19 {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }
    // 超时后再读一次，只有仍为空且文件足够旧才回收；避免误删其他写入者刚发布的代名。
    match std::fs::read_to_string(&path) {
        Ok(text) => {
            let generation = text.trim();
            if is_strict_generation_name(generation) {
                return Ok(Some(generation.to_string()));
            }
            if !generation.is_empty() {
                return Ok(None);
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    }
    let meta = match std::fs::metadata(&path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let now_ms = u64::try_from(wall_clock_ms()).unwrap_or(0);
    let mtime_ms = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(now_ms);
    if now_ms.saturating_sub(mtime_ms) < EMPTY_CURRENT_STALE_MS {
        return Ok(None);
    }
    match std::fs::remove_file(&path) {
        Ok(()) => Ok(None),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

/// 流式计算文件 SHA-256（小写十六进制）。
pub(crate) fn hash_file(path: &Path) -> Result<String, StorageError> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    Ok(hex(&hasher.finalize()))
}

fn file_meta(path: &Path) -> (i64, i64) {
    let Ok(meta) = std::fs::metadata(path) else {
        return (0, 0);
    };
    let size = i64::try_from(meta.len()).unwrap_or(i64::MAX);
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0);
    (size, mtime)
}

/// 只对排序后的键集合求哈希（键之间用 `\n` 分隔，不掺每键内容哈希）。
///
/// 内部先排序，调用方无需保证顺序；集合相同则摘要稳定。
fn key_set_sha256<'a>(keys: impl Iterator<Item = &'a str>) -> String {
    let mut sorted: Vec<&str> = keys.collect();
    sorted.sort_unstable();
    let mut hasher = Sha256::new();
    for key in sorted {
        hasher.update(key.as_bytes());
        hasher.update(b"\n");
    }
    hex(&hasher.finalize())
}

/// 扫描已打开的库：引用键、引用计数、本地哈希/大小/时间与照片代。
///
/// 只读：不迁移、不写库；`photo_root` 是 `<app support>/rstar-photos`。
pub fn scan_photo_refs(conn: &Connection, photo_root: &Path) -> Result<PhotoScan, StorageError> {
    let (refs, legacy) = collect_refs(conn)?;
    let generation = current_generation(photo_root).unwrap_or_default();
    let photos_dir = if generation.is_empty() {
        None
    } else {
        Some(photo_root.join(&generation).join("photos"))
    };
    let mut photos = Vec::with_capacity(refs.len());
    for (key, ref_count) in refs {
        let expected = photos_dir.as_ref().map(|dir| dir.join(&key));
        let path_text = expected
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        let (sha256, size, mtime_ms, missing) = match expected.as_ref().filter(|p| p.is_file()) {
            Some(path) => {
                let (size, mtime_ms) = file_meta(path);
                (hash_file(path)?, size, mtime_ms, false)
            }
            None => (String::new(), 0, 0, true),
        };
        photos.push(PhotoRef {
            key,
            ref_count,
            path: path_text,
            sha256,
            size,
            mtime_ms,
            missing,
        });
    }
    let key_set = key_set_sha256(photos.iter().map(|p| p.key.as_str()));
    Ok(PhotoScan {
        photos,
        legacy_absolute: legacy.into_iter().collect(),
        key_set_sha256: key_set,
        generation,
    })
}

/// 扫描一个快照文件（只读打开）；不迁移、不修改。
pub fn scan_snapshot(db_path: &Path, photo_root: &Path) -> Result<PhotoScan, StorageError> {
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    scan_photo_refs(&conn, photo_root)
}

/// 从**刚生成的快照**生成 `meta/<base>.meta.json`。
///
/// 绝不对活库调用：快照生成后仍可能继续记账，live 库的引用键与上传中的
/// 快照不一致。`manifest_version` 由同步侧传入（批次 1 尚无 manifest 时为 0）。
pub fn create_ledger_meta(
    db_path: &Path,
    photo_root: &Path,
    manifest_version: i64,
) -> Result<LedgerMeta, StorageError> {
    if !db_path.is_file() {
        return Err(StorageError::Invalid("快照文件不存在".into()));
    }
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let schema_version = i64::from(crate::migrate::current_version(&conn)?);
    let (detail_count, amount_sum_cents): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details WHERE deleted = 0",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    let scan = scan_photo_refs(&conn, photo_root)?;
    drop(conn);
    let ledger_sha256 = hash_file(db_path)?;
    let ledger_name = db_path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let missing_photo_keys: Vec<String> = scan
        .photos
        .iter()
        .filter(|p| p.missing)
        .map(|p| p.key.clone())
        .collect();
    let created_ms = wall_clock_ms();
    let meta_dir = db_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("meta");
    let stem = db_path
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| "ledger".to_string());
    let path = meta_dir.join(format!("{stem}.meta.json"));
    let meta = LedgerMeta {
        path: path.clone(),
        ledger_name,
        ledger_sha256,
        created_ms,
        schema_version,
        detail_count,
        amount_sum_cents,
        photo_manifest_version: manifest_version,
        photo_key_set_sha256: scan.key_set_sha256.clone(),
        photo_count: i64::try_from(scan.photos.len()).unwrap_or(i64::MAX),
        missing_photo_keys,
    };
    write_atomic(&path, meta.to_json().as_bytes())?;
    Ok(meta)
}

impl LedgerMeta {
    /// 序列化为 `rstar-ledger-meta/v1` JSON（字段名与 Dart/云端约定一致）。
    fn to_json(&self) -> String {
        let missing = self
            .missing_photo_keys
            .iter()
            .map(|k| format!("\"{}\"", json_escape(k)))
            .collect::<Vec<_>>()
            .join(",");
        format!(
            "{{\"format\":\"rstar-ledger-meta/v1\",\"ledger_name\":\"{}\",\
             \"ledger_sha256\":\"{}\",\"created_ms\":{},\"schema_version\":{},\
             \"detail_count\":{},\"amount_sum_cents\":{},\
             \"photo_manifest_version\":{},\"photo_key_set_sha256\":\"{}\",\
             \"photo_count\":{},\"missing_photo_keys\":[{}]}}",
            json_escape(&self.ledger_name),
            json_escape(&self.ledger_sha256),
            self.created_ms,
            self.schema_version,
            self.detail_count,
            self.amount_sum_cents,
            self.photo_manifest_version,
            json_escape(&self.photo_key_set_sha256),
            self.photo_count,
            missing,
        )
    }
}

/// 同步状态目录（`<db parent>/rstar-photo-sync`）。
pub fn sync_dir_for_db(db_path: &Path) -> PathBuf {
    db_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(PHOTO_SYNC_DIR)
}

/// 读取 db-epoch；文件不存在或不可解析返回 None。
pub fn read_db_epoch(db_path: &Path) -> Result<Option<DbEpoch>, StorageError> {
    let path = sync_dir_for_db(db_path).join(DB_EPOCH_FILE);
    let text = match std::fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let Some(epoch) = json_i64(&text, "epoch") else {
        return Ok(None);
    };
    let at_ms = json_i64(&text, "at_ms").unwrap_or(0);
    Ok(Some(DbEpoch { epoch, at_ms }))
}

/// 换库/导入成功后自增 db-epoch（临时文件 + `sync_all` + rename）。
///
/// `reason` 只接受调用方常量：`db_restore` / `rstar_restore` / `import` /
/// `startup_recovery`。
pub fn bump_db_epoch(db_path: &Path, reason: &str, now_ms: i64) -> Result<i64, StorageError> {
    let current = read_db_epoch(db_path)?.map(|e| e.epoch).unwrap_or(0);
    let next = current.saturating_add(1);
    let path = sync_dir_for_db(db_path).join(DB_EPOCH_FILE);
    let text = format!(
        "{{\"epoch\":{next},\"at_ms\":{now_ms},\"reason\":\"{}\"}}",
        json_escape(reason)
    );
    write_atomic(&path, text.as_bytes())?;
    Ok(next)
}

/// 追加显式删除操作（一行一个 JSON）。返回写入条数。
///
/// 调用方必须已在事务提交后调用；本函数只追加，不改账本、不生成扫描差异。
pub fn append_delete_ops(db_path: &Path, ops: &[DeleteOp]) -> Result<usize, StorageError> {
    if ops.is_empty() {
        return Ok(0);
    }
    let dir = sync_dir_for_db(db_path);
    std::fs::create_dir_all(&dir)?;
    let path = dir.join(DELETE_OPS_FILE);
    let mut file = OpenOptions::new().create(true).append(true).open(&path)?;
    for op in ops {
        let op_id = new_op_id(op);
        let sha256 = match op.sha256.as_deref() {
            Some(value) => format!("\"{}\"", json_escape(value)),
            None => "null".to_string(),
        };
        let line = format!(
            "{{\"op_id\":\"{}\",\"key\":\"{}\",\"sha256\":{},\"deleted_ms\":{},\
             \"source\":\"{}\",\"detail_id\":{}}}\n",
            json_escape(&op_id),
            json_escape(&op.key),
            sha256,
            op.deleted_ms,
            op.source.as_str(),
            op.detail_id,
        );
        file.write_all(line.as_bytes())?;
    }
    file.flush()?;
    file.sync_all()?;
    Ok(ops.len())
}

fn new_op_id(op: &DeleteOp) -> String {
    let seq = OP_SEQ.fetch_add(1, Ordering::Relaxed);
    let mut hasher = Sha256::new();
    hasher.update(op.source.as_str().as_bytes());
    hasher.update(b"|");
    hasher.update(op.detail_id.to_le_bytes());
    hasher.update(b"|");
    hasher.update(op.deleted_ms.to_le_bytes());
    hasher.update(b"|");
    hasher.update(op.key.as_bytes());
    hasher.update(b"|");
    hasher.update(std::process::id().to_le_bytes());
    hasher.update(b"|");
    hasher.update(seq.to_le_bytes());
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    hasher.update(nanos.to_le_bytes());
    hex(&hasher.finalize())
}

fn wall_clock_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

/// 原子写：同目录临时文件 + `sync_all` + rename（Windows 上 rename 覆盖已存在文件）。
fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), StorageError> {
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(dir)?;
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "photo-sync".to_string());
    let seq = OP_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = dir.join(format!(".{name}.{}-{nanos}-{seq}.tmp", std::process::id()));
    {
        let mut file = File::create(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    std::fs::rename(&tmp, path)?;
    Ok(())
}

/// 小写十六进制。
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// JSON 字符串转义（键已校验无控制字符；这里仍防御式处理）。
fn json_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

/// 从本应用自己生成的扁平 JSON 里取一个整数字段（不引入 JSON 依赖）。
fn json_i64(text: &str, key: &str) -> Option<i64> {
    let needle = format!("\"{key}\"");
    let start = text.find(&needle)?;
    let rest = text.get(start + needle.len()..)?;
    let colon = rest.find(':')?;
    let after = rest.get(colon + 1..)?.trim_start();
    let digits: String = after
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == '-')
        .collect();
    digits.parse().ok()
}

/// `.import-staging/` 目录名（位于 `<photo_root>` 下，与 `CURRENT` 同卷）。
pub(crate) const IMPORT_STAGING_DIR: &str = ".import-staging";
/// 导入残留（孤儿文件/过期 staging）的最小回收年龄：1 小时。
pub(crate) const IMPORT_ORPHAN_MIN_AGE_MS: i64 = 3_600_000;
/// 单张图片字节上限（8 MiB，photo-package-v1 冻结）。
pub(crate) const MAX_IMPORT_PHOTO_BYTES: u64 = 8 * 1024 * 1024;

/// 照片代写锁守卫：与 `ensure_current_photos_dir`/`publish`/`settle` 共用
/// [`CURRENT_PUBLISH_LOCK`]。持有该守卫时**禁止**进入任何 `with_conn`/DB 入口，
/// 也不得再次调用 `ensure_current_photos_dir`（会重复加锁）。
pub(crate) fn lock_current_generation() -> std::sync::MutexGuard<'static, ()> {
    CURRENT_PUBLISH_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 只读读取当前严格合法的照片代名（不加锁；调用方需要一致性时先持有
/// [`lock_current_generation`]）。
pub(crate) fn current_generation_name(photo_root: &Path) -> Option<String> {
    current_generation(photo_root)
}

/// 当前照片代状态（用于导入预检区分「缺失可新建」与「存在但非法」）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum CurrentGenerationState {
    /// `CURRENT` 文件不存在。
    Missing,
    /// `CURRENT` 为空（旧版/崩溃残留，由 `ensure_current_photos_dir` 的既有规则恢复）。
    Empty,
    /// 严格合法代名。
    Valid(String),
    /// 存在但内容非法（不得覆盖）。
    Invalid,
}

/// 只读读取 `CURRENT` 状态（不加锁）。
pub(crate) fn current_generation_state(photo_root: &Path) -> CurrentGenerationState {
    match std::fs::read_to_string(photo_root.join(CURRENT_FILE)) {
        Ok(text) => {
            let generation = text.trim();
            if is_strict_generation_name(generation) {
                CurrentGenerationState::Valid(generation.to_string())
            } else if generation.is_empty() {
                CurrentGenerationState::Empty
            } else {
                CurrentGenerationState::Invalid
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            CurrentGenerationState::Missing
        }
        Err(_) => CurrentGenerationState::Invalid,
    }
}

/// 把 `img_json` 的某个原始引用规范化成相对键；非法/历史绝对路径返回 `None`。
pub(crate) fn photo_key_of(raw: &str) -> Option<String> {
    match normalize_ref(raw) {
        Normalized::Key(key) => Some(key),
        _ => None,
    }
}

/// 全表引用（明细 `img_json` + 成员头像，含软删行）。
pub(crate) fn all_referenced_keys(
    conn: &Connection,
) -> Result<(BTreeMap<String, i64>, BTreeSet<String>), StorageError> {
    collect_all_refs(conn)
}

/// 活跃导入会话的保护集合：清理孤儿时既不删活跃会话已落位的文件，也不删
/// 正在写入的 staging 目录。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ImportOrphanProtection {
    /// 活跃会话已落位/即将提交的相对键（如 `book_1/import_<64hex>.jpg`）。
    pub active_created_keys: BTreeSet<String>,
    /// 活跃会话的 staging 目录编号（`.import-staging/<session_id>/`）。
    pub active_staging_sessions: BTreeSet<i64>,
}

fn photo_storage_err(detail: &str) -> StorageError {
    StorageError::Invalid(format!("PHOTO_PKG_ERR:photo_storage_error: {detail}"))
}

/// staging 内已完成校验的图片文件（位于 `<photo_root>/.import-staging/<session>/`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StagedPhotoFile {
    /// 原始字节 SHA-256（小写十六进制）。
    pub sha256: String,
    /// 规范扩展名（`jpg`/`png`/`webp`）。
    pub ext: String,
    /// staging 内最终路径 `<sha256>.<ext>`。
    pub path: PathBuf,
}

/// 把一张图片流式写入 staging：`<sha>.<ext>.part` → flush/sync → rename 为
/// staging 内容名 `<sha>.<ext>`。校验字节数与 SHA-256 后才改名，任何失败清理 `.part`。
///
/// 只写 staging（锁外），绝不直接写最终照片路径。
pub(crate) fn stage_photo_from_reader<R: Read>(
    staging_dir: &Path,
    expected_sha256: &str,
    ext: &str,
    reader: &mut R,
    declared_size: u64,
) -> Result<StagedPhotoFile, StorageError> {
    if declared_size > MAX_IMPORT_PHOTO_BYTES {
        return Err(StorageError::Invalid(
            "PHOTO_PKG_ERR:photo_too_large: 单张图片超过 8 MiB".into(),
        ));
    }
    std::fs::create_dir_all(staging_dir).map_err(|_| photo_storage_err("创建 staging 目录失败"))?;
    let final_name = format!("{expected_sha256}.{ext}");
    let final_path = staging_dir.join(&final_name);
    if final_path.is_file() && hash_file(&final_path)? == expected_sha256 {
        // 同内容已在 staging（同包多路径同内容只写一份），仍消费并校验本轮字节，
        // 避免跳过对压缩包内容的真实性校验。
        let mut hasher = Sha256::new();
        let mut total = 0u64;
        let mut buf = [0u8; 64 * 1024];
        loop {
            let n = reader.read(&mut buf).map_err(|_| {
                StorageError::Invalid("PHOTO_PKG_ERR:invalid_zip: 读取压缩包图片条目失败".into())
            })?;
            if n == 0 {
                break;
            }
            total = total.saturating_add(n as u64);
            if total > declared_size {
                return Err(StorageError::Invalid(
                    "PHOTO_PKG_ERR:invalid_zip: 图片实际字节超过声明大小".into(),
                ));
            }
            hasher.update(&buf[..n]);
        }
        if total != declared_size {
            return Err(StorageError::Invalid(
                "PHOTO_PKG_ERR:invalid_zip: 图片实际字节与声明大小不符".into(),
            ));
        }
        if hex(&hasher.finalize()) != expected_sha256 {
            return Err(StorageError::Invalid(
                "PHOTO_PKG_ERR:hash_mismatch: 图片 SHA-256 不匹配".into(),
            ));
        }
        return Ok(StagedPhotoFile {
            sha256: expected_sha256.to_string(),
            ext: ext.to_string(),
            path: final_path,
        });
    }
    let part_name = format!("{final_name}.part");
    let part_path = staging_dir.join(&part_name);
    let _ = std::fs::remove_file(&part_path);
    let mut hasher = Sha256::new();
    let mut total = 0u64;
    let mut buf = [0u8; 64 * 1024];
    let mut file = match OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&part_path)
    {
        Ok(f) => f,
        Err(_) => return Err(photo_storage_err("创建 staging 临时文件失败")),
    };
    let staged: Result<(), StorageError> = (|| {
        loop {
            let n = reader.read(&mut buf).map_err(|_| {
                StorageError::Invalid("PHOTO_PKG_ERR:invalid_zip: 读取压缩包图片条目失败".into())
            })?;
            if n == 0 {
                break;
            }
            total = total.saturating_add(n as u64);
            if total > declared_size {
                return Err(StorageError::Invalid(
                    "PHOTO_PKG_ERR:invalid_zip: 图片实际字节超过声明大小".into(),
                ));
            }
            hasher.update(&buf[..n]);
            file.write_all(&buf[..n])
                .map_err(|_| photo_storage_err("写入 staging 临时文件失败"))?;
        }
        if total != declared_size {
            return Err(StorageError::Invalid(
                "PHOTO_PKG_ERR:invalid_zip: 图片实际字节与声明大小不符".into(),
            ));
        }
        if hex(&hasher.finalize()) != expected_sha256 {
            return Err(StorageError::Invalid(
                "PHOTO_PKG_ERR:hash_mismatch: 图片 SHA-256 不匹配".into(),
            ));
        }
        file.flush()
            .map_err(|_| photo_storage_err("刷新 staging 临时文件失败"))?;
        file.sync_all()
            .map_err(|_| photo_storage_err("同步 staging 临时文件失败"))?;
        Ok(())
    })();
    drop(file);
    if let Err(err) = staged {
        let _ = std::fs::remove_file(&part_path);
        return Err(err);
    }
    if std::fs::rename(&part_path, &final_path).is_err() {
        // 同名内容已存在（例如同包并发 staging）：内容寻址名相同，可复用。
        if final_path.is_file() && hash_file(&final_path)? == expected_sha256 {
            let _ = std::fs::remove_file(&part_path);
        } else {
            let _ = std::fs::remove_file(&part_path);
            return Err(photo_storage_err("staging 内容名已存在且内容不一致"));
        }
    }
    Ok(StagedPhotoFile {
        sha256: expected_sha256.to_string(),
        ext: ext.to_string(),
        path: final_path,
    })
}

/// staging 文件原子落位的结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PlaceOutcome {
    /// 本次新落位（失败需回删）。
    New,
    /// 已存在同名同内容文件，复用既有文件。
    Reused,
}

/// 把 staging 文件原子落位到最终内容寻址路径（优先同卷 hard_link，失败时回退 rename）。
///
/// - 目标已存在且 SHA-256 相同 → 复用，不覆盖；同名异内容 → `photo_storage_error`；
/// - 最终路径从不直接打开写入（写入只发生在 staging 的 `.part`）。
pub(crate) fn place_staged_atomic(
    staged_path: &Path,
    expected_sha256: &str,
    final_dir: &Path,
    final_name: &str,
) -> Result<PlaceOutcome, StorageError> {
    std::fs::create_dir_all(final_dir)
        .map_err(|e| photo_storage_err(&format!("创建照片目录失败: {}", e.kind())))?;
    let final_path = final_dir.join(final_name);
    let check_existing = || -> Result<Option<PlaceOutcome>, StorageError> {
        match std::fs::symlink_metadata(&final_path) {
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.is_file() {
                    return Err(photo_storage_err("最终路径不是普通文件"));
                }
                let existing =
                    hash_file(&final_path).map_err(|_| photo_storage_err("读取既有照片失败"))?;
                if existing == expected_sha256 {
                    Ok(Some(PlaceOutcome::Reused))
                } else {
                    Err(photo_storage_err("同名照片内容不一致，拒绝覆盖"))
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(_) => Err(photo_storage_err("检查既有照片失败")),
        }
    };
    if let Some(outcome) = check_existing()? {
        let _ = std::fs::remove_file(staged_path);
        return Ok(outcome);
    }
    match std::fs::hard_link(staged_path, &final_path) {
        Ok(()) => {
            let _ = std::fs::remove_file(staged_path);
            return Ok(PlaceOutcome::New);
        }
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
            if let Some(outcome) = check_existing()? {
                let _ = std::fs::remove_file(staged_path);
                return Ok(outcome);
            }
        }
        Err(_) => {}
    }
    match std::fs::rename(staged_path, &final_path) {
        Ok(()) => Ok(PlaceOutcome::New),
        Err(_) => {
            // 竞态：目标刚被其他写入者创建（Windows rename 遇已存在失败）。
            if let Some(outcome) = check_existing()? {
                let _ = std::fs::remove_file(staged_path);
                return Ok(outcome);
            }
            Err(photo_storage_err("照片原子落位失败"))
        }
    }
}

/// 是否为内容寻址导入文件名 `import_<64 lowercase hex>.<jpg|png|webp>`。
fn is_import_content_name(name: &str) -> bool {
    let Some(rest) = name.strip_prefix("import_") else {
        return false;
    };
    let Some((stem, ext)) = rest.rsplit_once('.') else {
        return false;
    };
    matches!(ext, "jpg" | "png" | "webp")
        && stem.len() == 64
        && stem
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn mtime_ms_of(meta: &std::fs::Metadata) -> Option<i64> {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// 收集目录（不跟随符号链接）内所有普通文件路径。
fn collect_regular_files(dir: &Path, out: &mut Vec<PathBuf>) -> Result<(), StorageError> {
    let read = match std::fs::read_dir(dir) {
        Ok(read) => read,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    for entry in read {
        let entry = entry?;
        let file_type = entry.file_type()?;
        if file_type.is_dir() {
            collect_regular_files(&entry.path(), out)?;
        } else if file_type.is_file() {
            out.push(entry.path());
        }
    }
    Ok(())
}

/// 清理导入残留（ADR-0092）：只删当前书当前代
/// `photos/book_<book_id>/import_<64hex>.<ext>` 中未被任何明细/头像（含软删/回收站）
/// 引用、不在活跃会话 `created_files`、且 mtime 早于 `now_ms - 1h` 的文件；同时清理
/// 超龄且非活跃的 `.import-staging/<session_id>/` 目录。
///
/// 调用方须已持写门/连接锁（或正在执行只读恢复）；函数内部只取照片代写锁，不做 DB 写入。
pub fn prune_import_orphans(
    conn: &Connection,
    photo_root: &Path,
    book_id: i64,
    now_ms: i64,
    protection: &ImportOrphanProtection,
) -> Result<usize, StorageError> {
    let cutoff = now_ms.saturating_sub(IMPORT_ORPHAN_MIN_AGE_MS);
    let mut removed = 0usize;
    // 先取 DB 引用快照，再拿照片代写锁做纯文件操作：保持「DB → 照片代写锁」的
    // 全局锁顺序，避免在持照片锁时访问 DB。
    let (refs, legacy) = collect_all_refs(conn)?;
    let _generation = lock_current_generation();
    if let Some(photos_dir) = current_photos_dir(photo_root) {
        let dir = photos_dir.join(format!("book_{book_id}"));
        if dir.is_dir() {
            let read = std::fs::read_dir(&dir)?;
            for entry in read {
                let entry = entry?;
                let file_type = entry.file_type()?;
                if !file_type.is_file() {
                    continue;
                }
                let name = entry.file_name().to_string_lossy().into_owned();
                if !is_import_content_name(&name) {
                    continue;
                }
                let key = format!("book_{book_id}/{name}");
                if refs.contains_key(&key) || protection.active_created_keys.contains(&key) {
                    continue;
                }
                let path = entry.path();
                if legacy.iter().any(|raw| Path::new(raw) == path) {
                    continue;
                }
                let meta = entry.metadata()?;
                let Some(mtime) = mtime_ms_of(&meta) else {
                    continue;
                };
                if mtime >= cutoff {
                    continue;
                }
                match std::fs::remove_file(&path) {
                    Ok(()) => removed = removed.saturating_add(1),
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error.into()),
                }
            }
        }
    }
    let staging_root = photo_root.join(IMPORT_STAGING_DIR);
    if staging_root.is_dir() {
        let read = std::fs::read_dir(&staging_root)?;
        for entry in read {
            let entry = entry?;
            let file_type = entry.file_type()?;
            if !file_type.is_dir() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().into_owned();
            let Ok(session_id) = name.parse::<i64>() else {
                continue;
            };
            if protection.active_staging_sessions.contains(&session_id) {
                continue;
            }
            let dir = entry.path();
            let mut files = Vec::new();
            collect_regular_files(&dir, &mut files)?;
            // 有文件时以文件最新 mtime 判断（目录 mtime 在某些平台不可写/可能被读取更新）；
            // 空目录才回落到目录自身 mtime。
            let newest = if files.is_empty() {
                mtime_ms_of(&entry.metadata()?).unwrap_or(i64::MIN)
            } else {
                files
                    .iter()
                    .filter_map(|path| std::fs::metadata(path).ok())
                    .filter_map(|meta| mtime_ms_of(&meta))
                    .max()
                    .unwrap_or(i64::MIN)
            };
            if newest >= cutoff {
                continue;
            }
            let file_count = files.len();
            std::fs::remove_dir_all(&dir)?;
            removed = removed.saturating_add(file_count);
        }
    }
    Ok(removed)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    fn temp_root(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!(
            "rstar-photo-sync-{tag}-{}-{nanos}",
            std::process::id()
        ))
    }

    use crate::repo::{Book, BookRepo, Detail, DetailRepo, Member, MemberRepo};

    /// 建一个带 `CURRENT` 的临时照片根，返回（根目录, `photos/`）。
    fn setup_photo_root(tag: &str) -> (PathBuf, PathBuf) {
        let root = temp_root(tag);
        let photos = root.join("gen-test").join("photos");
        std::fs::create_dir_all(&photos).unwrap();
        std::fs::write(root.join(CURRENT_FILE), "gen-test").unwrap();
        (root, photos)
    }

    fn insert_book(conn: &rusqlite::Connection, name: &str) -> i64 {
        BookRepo::new(conn)
            .insert(&Book {
                name: name.into(),
                currency_id: 0,
                month_start: 1,
                sort: 9,
                ..Default::default()
            })
            .unwrap()
    }

    fn insert_detail_with_photos(conn: &rusqlite::Connection, book_id: i64, img_json: &str) -> i64 {
        DetailRepo::new(conn)
            .insert(&Detail {
                book_id,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                img_json: Some(img_json.to_string()),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap()
    }

    fn write_photo(dir: &PathBuf, name: &str) -> PathBuf {
        std::fs::create_dir_all(dir).unwrap();
        let path = dir.join(name);
        std::fs::write(&path, b"photo-bytes").unwrap();
        path
    }

    /// ① 彻底删除账本 A 只清 A 的照片，别的账本照片原样保留。
    #[test]
    fn purge_book_removes_only_its_own_photos() {
        let conn = crate::testutil::seeded_conn();
        let (root, photos) = setup_photo_root("purge-only-a");
        let book_a = insert_book(&conn, "A");
        let book_b = insert_book(&conn, "B");
        let dir_a = photos.join(format!("book_{book_a}"));
        let dir_b = photos.join(format!("book_{book_b}"));
        write_photo(&dir_a, "a.jpg");
        write_photo(&dir_a, "b.jpg");
        let keep = write_photo(&dir_b, "keep.jpg");
        insert_detail_with_photos(
            &conn,
            book_a,
            &format!(r#"{{"s":["book_{book_a}/a.jpg","book_{book_a}/b.jpg"]}}"#),
        );
        insert_detail_with_photos(
            &conn,
            book_b,
            &format!(r#"{{"s":["book_{book_b}/keep.jpg"]}}"#),
        );

        BookRepo::new(&conn).purge(book_a, &root).unwrap();

        assert!(!dir_a.exists(), "A 的照片目录应清空并删除");
        assert!(keep.is_file(), "B 的照片必须保留");
        assert!(
            orphan_photo_files(&conn, &root).unwrap().is_empty(),
            "清理后不应有孤儿文件"
        );
        std::fs::remove_dir_all(&root).ok();
    }

    /// ② 同一文件仍被其它账本明细 / 成员头像引用时保留；只删独属 A 的文件。
    #[test]
    fn purge_keeps_photos_still_referenced_elsewhere() {
        let conn = crate::testutil::seeded_conn();
        let (root, photos) = setup_photo_root("purge-shared");
        let book_a = insert_book(&conn, "A");
        let book_b = insert_book(&conn, "B");
        let dir_a = photos.join(format!("book_{book_a}"));
        let shared = write_photo(&dir_a, "shared.jpg");
        let only = write_photo(&dir_a, "only.jpg");
        let avatar = write_photo(&dir_a, "avatar.png");
        insert_detail_with_photos(
            &conn,
            book_a,
            &format!(r#"{{"s":["book_{book_a}/shared.jpg","book_{book_a}/only.jpg"]}}"#),
        );
        // B 的明细指向 A 目录下的同一路径：文件仍被引用，不能删。
        insert_detail_with_photos(
            &conn,
            book_b,
            &format!(r#"{{"s":["book_{book_a}/shared.jpg"]}}"#),
        );
        // B 的成员头像也指向 A 目录下的文件。
        MemberRepo::new(&conn)
            .insert(&Member {
                book_id: book_b,
                name: "头像成员".into(),
                avatar_path: Some(format!("rstar-photos/book_{book_a}/avatar.png")),
                ..Default::default()
            })
            .unwrap();

        BookRepo::new(&conn).purge(book_a, &root).unwrap();

        assert!(shared.is_file(), "被 B 明细引用的文件必须保留");
        assert!(avatar.is_file(), "被成员头像引用的文件必须保留");
        assert!(!only.exists(), "只被 A 引用的文件应删除");
        assert!(dir_a.is_dir(), "目录仍有文件，不能删除");
        std::fs::remove_dir_all(&root).ok();
    }

    /// ③ 文件删完目录为空时，目录本身也要删掉。
    #[test]
    fn purge_removes_empty_book_photo_dir() {
        let conn = crate::testutil::seeded_conn();
        let (root, photos) = setup_photo_root("purge-empty-dir");
        let book_a = insert_book(&conn, "A");
        let dir_a = photos.join(format!("book_{book_a}"));
        write_photo(&dir_a, "one.jpg");
        insert_detail_with_photos(
            &conn,
            book_a,
            &format!(r#"{{"s":["book_{book_a}/one.jpg"]}}"#),
        );

        BookRepo::new(&conn).purge(book_a, &root).unwrap();

        assert!(!dir_a.exists(), "清空后的 book 目录必须删除");
        std::fs::remove_dir_all(&root).ok();
    }

    /// ④ 软删（进回收站）不清照片；只有彻底删除才清。
    #[test]
    fn soft_delete_keeps_photos_until_purge() {
        let conn = crate::testutil::seeded_conn();
        let (root, photos) = setup_photo_root("soft-delete");
        let book_a = insert_book(&conn, "A");
        let dir_a = photos.join(format!("book_{book_a}"));
        let photo = write_photo(&dir_a, "still-needed.jpg");
        insert_detail_with_photos(
            &conn,
            book_a,
            &format!(r#"{{"s":["book_{book_a}/still-needed.jpg"]}}"#),
        );

        BookRepo::new(&conn).soft_delete(book_a).unwrap();
        assert!(photo.is_file(), "软删只进回收站，照片必须保留");

        BookRepo::new(&conn).purge(book_a, &root).unwrap();
        assert!(!photo.exists(), "彻底删除后照片应清理");
        assert!(!dir_a.exists(), "空目录应一并删除");
        std::fs::remove_dir_all(&root).ok();
    }

    /// 孤儿扫描：只报告无引用文件，引用中的文件不报告。
    #[test]
    fn orphan_scan_reports_only_unreferenced_files() {
        let conn = crate::testutil::seeded_conn();
        let (root, photos) = setup_photo_root("orphan-scan");
        let book_a = insert_book(&conn, "A");
        let dir_a = photos.join(format!("book_{book_a}"));
        let used = write_photo(&dir_a, "used.jpg");
        let orphan = write_photo(&dir_a, "orphan.jpg");
        insert_detail_with_photos(
            &conn,
            book_a,
            &format!(r#"{{"s":["book_{book_a}/used.jpg"]}}"#),
        );

        let found = orphan_photo_files(&conn, &root).unwrap();
        assert_eq!(found, vec![orphan], "只报告无引用文件");
        assert!(!found.contains(&used));
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn parses_keys_with_bracket_and_escapes() {
        let raw = r#"{"s":["book_1/a]b.jpg","rstar-photos/book_2/c\"d.jpg","book_1/e\\f.png"]}"#;
        let refs = parse_photo_refs(Some(raw));
        assert_eq!(
            refs,
            vec![
                "book_1/a]b.jpg".to_string(),
                "rstar-photos/book_2/c\"d.jpg".to_string(),
                "book_1/e\\f.png".to_string(),
            ]
        );
        let keys = keys_in_img_json(Some(raw));
        assert!(keys.contains("book_1/a]b.jpg"));
        assert!(keys.contains("book_2/c\"d.jpg"));
        // 反斜杠路径在规范化阶段被拒绝（不进键集合）。
        assert!(!keys.iter().any(|k| k.contains('\\')));
    }

    #[test]
    fn normalizes_prefix_and_rejects_unsafe_keys() {
        assert_eq!(
            normalize_ref("rstar-photos/book_1/a.jpg"),
            Normalized::Key("book_1/a.jpg".to_string())
        );
        assert!(matches!(
            normalize_ref("/data/user/0/x/rstar-photos/book_1/a.jpg"),
            Normalized::Legacy(_)
        ));
        assert!(matches!(
            normalize_ref("C:/photos/book_1/a.jpg"),
            Normalized::Legacy(_)
        ));
        assert!(matches!(
            normalize_ref("/book_1/x.jpg"),
            Normalized::Legacy(_)
        ));
        for bad in [
            "",
            "book_1/../x.jpg",
            "book_1/./x.jpg",
            "book_1\\x.jpg",
            "book_1//x.jpg",
            "book_1/",
        ] {
            assert!(
                matches!(normalize_ref(bad), Normalized::Invalid),
                "应拒绝：{bad}"
            );
        }
        let long = format!("book_1/{}", "a".repeat(MAX_KEY_CHARS));
        assert!(matches!(normalize_ref(&long), Normalized::Invalid));
    }

    #[test]
    fn hash_same_content_different_name_is_equal() {
        let root = temp_root("hash");
        std::fs::create_dir_all(&root).unwrap();
        let a = root.join("a.jpg");
        let b = root.join("b.jpg");
        let c = root.join("c.jpg");
        std::fs::write(&a, b"same-photo-bytes").unwrap();
        std::fs::write(&b, b"same-photo-bytes").unwrap();
        std::fs::write(&c, b"other-photo-bytes").unwrap();
        assert_eq!(hash_file(&a).unwrap(), hash_file(&b).unwrap());
        assert_ne!(hash_file(&a).unwrap(), hash_file(&c).unwrap());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn scan_counts_deleted_rows_and_missing_files() {
        let conn = crate::testutil::seeded_conn();
        let root = temp_root("scan");
        let gen = root.join("gen-test");
        std::fs::create_dir_all(gen.join("photos").join("book_1")).unwrap();
        std::fs::write(gen.join("photos").join("book_1").join("a.jpg"), b"aaa").unwrap();
        std::fs::write(root.join(CURRENT_FILE), "gen-test").unwrap();
        let img = r#"{"s":["book_1/a.jpg","rstar-photos/book_1/gone.jpg"]}"#;
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json)
             VALUES (9001, 1, 0, 1000, 100, ?1)",
            [img],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json, deleted)
             VALUES (9002, 1, 0, 2000, 200, ?1, 1)",
            [img],
        )
        .unwrap();

        let scan = scan_photo_refs(&conn, &root).unwrap();
        assert_eq!(scan.generation, "gen-test");
        assert_eq!(scan.photos.len(), 2);
        let a = scan
            .photos
            .iter()
            .find(|p| p.key == "book_1/a.jpg")
            .unwrap();
        assert_eq!(a.ref_count, 2, "软删行也计入引用");
        assert_eq!(a.size, 3);
        assert!(!a.missing);
        assert_eq!(a.sha256.len(), 64);
        let gone = scan
            .photos
            .iter()
            .find(|p| p.key == "book_1/gone.jpg")
            .unwrap();
        assert!(gone.missing);
        assert!(gone.sha256.is_empty());
        assert_eq!(scan.key_set_sha256.len(), 64);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn backup_photo_keys_includes_avatars_but_cloud_scan_stays_details_only() {
        let conn = crate::testutil::seeded_conn();
        let (root, photos) = setup_photo_root("backup-avatar");
        let book_a = insert_book(&conn, "A");
        let dir_a = photos.join(format!("book_{book_a}"));
        write_photo(&dir_a, "detail.jpg");
        write_photo(&dir_a, "avatar.png");
        insert_detail_with_photos(
            &conn,
            book_a,
            &format!(r#"{{"s":["book_{book_a}/detail.jpg"]}}"#),
        );
        MemberRepo::new(&conn)
            .insert(&Member {
                book_id: book_a,
                name: "头像成员".into(),
                avatar_path: Some(format!("rstar-photos/book_{book_a}/avatar.png")),
                ..Default::default()
            })
            .unwrap();

        let backup = backup_photo_keys(&conn).unwrap();
        assert!(backup.contains(&format!("book_{book_a}/detail.jpg")));
        assert!(
            backup.contains(&format!("book_{book_a}/avatar.png")),
            "本地 .rstar 必须包含成员头像"
        );

        // 共享云端 photos/ 仍只扫明细 img_json，不扩头像、不触发 v2 manifest。
        let scan = scan_photo_refs(&conn, &root).unwrap();
        assert_eq!(scan.photos.len(), 1);
        assert_eq!(scan.photos[0].key, format!("book_{book_a}/detail.jpg"));
        assert!(!scan.photos.iter().any(|p| p.key.contains("avatar")));
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn keyset_hash_depends_only_on_key_set() {
        let one = key_set_sha256(["book_1/a.jpg", "book_1/b.jpg"].into_iter());
        let two = key_set_sha256(["book_1/b.jpg", "book_1/a.jpg"].into_iter());
        assert_eq!(one, two, "键集合相同则摘要相同");
        let other = key_set_sha256(["book_1/a.jpg", "book_1/c.jpg"].into_iter());
        assert_ne!(one, other);
    }

    #[test]
    fn create_meta_from_snapshot_lists_missing_keys() {
        let root = temp_root("meta");
        std::fs::create_dir_all(&root).unwrap();
        let db_path = root.join("rstar-20261211-143000.db");
        let conn = Connection::open(&db_path).unwrap();
        crate::migrate::migrate(&conn).unwrap();
        crate::seed::seed_default_data(&conn).unwrap();
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json)
             VALUES (1, 1, 0, 1000, 321, '{\"s\":[\"book_1/miss.jpg\"]}')",
            [],
        )
        .unwrap();
        drop(conn);

        let meta = create_ledger_meta(&db_path, &root.join("rstar-photos"), 42).unwrap();
        assert_eq!(meta.ledger_name, "rstar-20261211-143000.db");
        assert_eq!(
            meta.schema_version,
            i64::from(crate::migrate::SCHEMA_VERSION)
        );
        assert_eq!(meta.detail_count, 1);
        assert_eq!(meta.amount_sum_cents, 321);
        assert_eq!(meta.photo_manifest_version, 42);
        assert_eq!(meta.photo_count, 1);
        assert_eq!(meta.missing_photo_keys, vec!["book_1/miss.jpg"]);
        assert_eq!(meta.ledger_sha256.len(), 64);
        assert!(meta.path.is_file());
        let text = std::fs::read_to_string(&meta.path).unwrap();
        assert!(text.contains("\"format\":\"rstar-ledger-meta/v1\""));
        assert!(text.contains("\"missing_photo_keys\":[\"book_1/miss.jpg\"]"));
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn epoch_bump_is_monotonic_and_atomic() {
        let root = temp_root("epoch");
        std::fs::create_dir_all(&root).unwrap();
        let db_path = root.join("ledger.db");
        assert_eq!(read_db_epoch(&db_path).unwrap(), None);
        assert_eq!(bump_db_epoch(&db_path, "db_restore", 1000).unwrap(), 1);
        assert_eq!(
            bump_db_epoch(&db_path, "startup_recovery", 2000).unwrap(),
            2
        );
        let epoch = read_db_epoch(&db_path).unwrap().unwrap();
        assert_eq!(epoch.epoch, 2);
        assert_eq!(epoch.at_ms, 2000);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn append_ops_writes_only_given_explicit_ops() {
        let root = temp_root("ops");
        std::fs::create_dir_all(&root).unwrap();
        let db_path = root.join("ledger.db");
        let ops = vec![
            DeleteOp {
                key: "book_1/a.jpg".to_string(),
                sha256: None,
                deleted_ms: 10,
                source: DeleteSource::Unbind,
                detail_id: 7,
            },
            DeleteOp {
                key: "book_2/b.png".to_string(),
                sha256: Some("deadbeef".to_string()),
                deleted_ms: 11,
                source: DeleteSource::Purge,
                detail_id: 8,
            },
        ];
        assert_eq!(append_delete_ops(&db_path, &ops).unwrap(), 2);
        let log = std::fs::read_to_string(sync_dir_for_db(&db_path).join(DELETE_OPS_FILE)).unwrap();
        let lines: Vec<&str> = log.lines().collect();
        assert_eq!(lines.len(), 2);
        assert!(lines[0].contains("\"source\":\"unbind\""));
        assert!(lines[0].contains("\"detail_id\":7"));
        assert!(lines[0].contains("\"sha256\":null"));
        assert!(lines[1].contains("\"source\":\"purge\""));
        assert!(lines[1].contains("\"sha256\":\"deadbeef\""));
        assert_eq!(append_delete_ops(&db_path, &[]).unwrap(), 0);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn photo_copier_preserves_order_and_reuses_same_source() {
        let (root, photos) = setup_photo_root("copy-order");
        let src_dir = photos.join("book_1");
        std::fs::create_dir_all(&src_dir).unwrap();
        std::fs::write(src_dir.join("a.jpg"), b"alpha".as_slice()).unwrap();
        std::fs::write(src_dir.join("b.png"), b"beta".as_slice()).unwrap();
        let img = r#"{"s":["book_1/b.png","rstar-photos/book_1/a.jpg","book_1/b.png"]}"#;
        let mut copier = PhotoCopier::new(&root, 7).unwrap();
        let out = copier.rewrite_img_json(Some(img)).unwrap().unwrap();
        assert_eq!(
            parse_photo_refs(Some(&out)),
            vec![
                "book_7/b.png".to_string(),
                "book_7/a.jpg".to_string(),
                "book_7/b.png".to_string(),
            ]
        );
        let target_dir = photos.join("book_7");
        assert_eq!(
            std::fs::read(target_dir.join("b.png")).unwrap(),
            b"beta".as_slice()
        );
        assert_eq!(
            std::fs::read(target_dir.join("a.jpg")).unwrap(),
            b"alpha".as_slice()
        );
        // 源文件保持不动。
        assert_eq!(
            std::fs::read(src_dir.join("a.jpg")).unwrap(),
            b"alpha".as_slice()
        );
        assert!(copier.rewrite_img_json(None).unwrap().is_none());
        assert!(copier
            .rewrite_img_json(Some("{\"s\":[]}"))
            .unwrap()
            .is_none());
        copier.cleanup_created();
        assert!(!target_dir.join("b.png").exists());
        assert!(!target_dir.join("a.jpg").exists());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn photo_copier_skips_missing_sources_and_rewrites_legacy() {
        let (root, photos) = setup_photo_root("copy-missing");
        let src_dir = photos.join("book_1");
        write_photo(&src_dir, "keep.jpg");
        std::fs::write(src_dir.join("keep.jpg"), b"keep".as_slice()).unwrap();
        let legacy_dir = root.join("legacy");
        std::fs::create_dir_all(&legacy_dir).unwrap();
        let legacy_file = legacy_dir.join("old.jpg");
        std::fs::write(&legacy_file, b"legacy-photo".as_slice()).unwrap();
        let legacy_str = legacy_file.to_string_lossy().replace('\\', "/");
        let legacy_gone = format!("{legacy_str}.gone");
        let img = format!(
            r#"{{"s":["book_1/missing.jpg","book_1/keep.jpg","{}","{}"]}}"#,
            legacy_str, legacy_gone
        );
        let mut copier = PhotoCopier::new(&root, 2).unwrap();
        let out = copier.rewrite_img_json(Some(&img)).unwrap().unwrap();
        let refs = parse_photo_refs(Some(&out));
        assert_eq!(refs.len(), 2);
        assert_eq!(refs[0], "book_2/keep.jpg");
        assert_eq!(refs[1], "book_2/old.jpg");
        assert!(!out.contains("missing.jpg"));
        assert!(!out.contains("legacy"));
        assert_eq!(
            std::fs::read(photos.join("book_2").join("old.jpg")).unwrap(),
            b"legacy-photo".as_slice()
        );
        // 全部缺失 → 移除整条图片引用。
        let all_missing = copier
            .rewrite_img_json(Some(r#"{"s":["book_1/nope.jpg"]}"#))
            .unwrap();
        assert!(all_missing.is_none());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn photo_copier_rejects_invalid_paths_and_requires_current_only_with_refs() {
        let (root, photos) = setup_photo_root("copy-invalid");
        let mut copier = PhotoCopier::new(&root, 3).unwrap();
        for bad in [
            r#"{"s":["book_1/../x.jpg"]}"#,
            r#"{"s":["book_1\\x.jpg"]}"#,
            r#"{"s":["C:/photos/../x.jpg"]}"#,
        ] {
            assert!(
                matches!(
                    copier.rewrite_img_json(Some(bad)),
                    Err(PhotoCopyError::InvalidPath(_))
                ),
                "应拒绝：{bad}"
            );
        }
        // 目录不是常规文件 → 拒绝。
        std::fs::create_dir_all(photos.join("book_1").join("dir.jpg")).unwrap();
        assert!(matches!(
            copier.rewrite_img_json(Some(r#"{"s":["book_1/dir.jpg"]}"#)),
            Err(PhotoCopyError::InvalidPath(_))
        ));
        std::fs::remove_dir_all(&root).ok();

        // CURRENT 缺失：无图片引用照常成功；有图片引用才报 NoCurrentGeneration。
        let bare = temp_root("copy-no-current");
        std::fs::create_dir_all(&bare).unwrap();
        let mut copier = PhotoCopier::new(&bare, 3).unwrap();
        assert!(copier.rewrite_img_json(None).unwrap().is_none());
        assert!(matches!(
            copier.rewrite_img_json(Some(r#"{"s":["book_1/a.jpg"]}"#)),
            Err(PhotoCopyError::NoCurrentGeneration)
        ));
        std::fs::remove_dir_all(&bare).ok();
    }

    #[test]
    fn photo_copier_reuses_equal_target_and_suffixes_conflicts() {
        let (root, photos) = setup_photo_root("copy-conflict");
        let src_a = photos.join("book_1").join("a.jpg");
        std::fs::create_dir_all(src_a.parent().unwrap()).unwrap();
        std::fs::write(&src_a, b"same".as_slice()).unwrap();
        let target_dir = photos.join("book_5");
        std::fs::create_dir_all(&target_dir).unwrap();
        std::fs::write(target_dir.join("same.jpg"), b"identical".as_slice()).unwrap();
        // 目标已存在同名同内容：直接复用，cleanup 不删既有文件。
        let src_same = photos.join("book_1").join("same.jpg");
        std::fs::write(&src_same, b"identical".as_slice()).unwrap();
        let mut copier = PhotoCopier::new(&root, 5).unwrap();
        let out = copier
            .rewrite_img_json(Some(r#"{"s":["book_1/same.jpg"]}"#))
            .unwrap()
            .unwrap();
        assert_eq!(
            parse_photo_refs(Some(&out)),
            vec!["book_5/same.jpg".to_string()]
        );
        copier.cleanup_created();
        assert_eq!(
            std::fs::read(target_dir.join("same.jpg")).unwrap(),
            b"identical".as_slice()
        );

        // 同名不同内容：生成 a_1.jpg；再次不同内容生成 a_2.jpg。
        std::fs::write(target_dir.join("a.jpg"), b"existing-a".as_slice()).unwrap();
        let mut copier = PhotoCopier::new(&root, 5).unwrap();
        let out = copier
            .rewrite_img_json(Some(r#"{"s":["book_1/a.jpg"]}"#))
            .unwrap()
            .unwrap();
        assert_eq!(
            parse_photo_refs(Some(&out)),
            vec!["book_5/a_1.jpg".to_string()]
        );
        assert_eq!(
            std::fs::read(target_dir.join("a_1.jpg")).unwrap(),
            b"same".as_slice()
        );
        copier.cleanup_created();
        assert!(!target_dir.join("a_1.jpg").exists());
        assert_eq!(
            std::fs::read(target_dir.join("a.jpg")).unwrap(),
            b"existing-a".as_slice()
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn photo_copier_sanitizes_target_names_for_dart_regex() {
        let (root, photos) = setup_photo_root("copy-names");
        let src_dir = photos.join("book_1");
        std::fs::create_dir_all(&src_dir).unwrap();
        std::fs::write(src_dir.join("a]b c.jpg"), b"weird").unwrap();
        let mut copier = PhotoCopier::new(&root, 9).unwrap();
        let out = copier
            .rewrite_img_json(Some(r#"{"s":["book_1/a]b c.jpg"]}"#))
            .unwrap()
            .unwrap();
        let refs = parse_photo_refs(Some(&out));
        assert_eq!(refs, vec!["book_9/a_b_c.jpg".to_string()]);
        assert!(refs.iter().all(|r| !r.contains(']') && !r.contains('\\')));
        assert!(!out.contains("a]b"));
        assert!(photos.join("book_9").join("a_b_c.jpg").is_file());
        std::fs::remove_dir_all(&root).ok();
    }

    #[cfg(unix)]
    #[test]
    fn photo_copier_rejects_symlink_sources() {
        use std::os::unix::fs::symlink;
        let (root, photos) = setup_photo_root("copy-symlink");
        let src_dir = photos.join("book_1");
        std::fs::create_dir_all(&src_dir).unwrap();
        let real = root.join("real.jpg");
        std::fs::write(&real, b"real").unwrap();
        symlink(&real, src_dir.join("link.jpg")).unwrap();
        let mut copier = PhotoCopier::new(&root, 4).unwrap();
        assert!(matches!(
            copier.rewrite_img_json(Some(r#"{"s":["book_1/link.jpg"]}"#)),
            Err(PhotoCopyError::InvalidPath(_))
        ));
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn photo_copier_new_rejects_bad_target_book() {
        let root = temp_root("copy-bad-target");
        assert!(matches!(
            PhotoCopier::new(&root, 0),
            Err(PhotoCopyError::InvalidPath(_))
        ));
    }

    #[test]
    fn photo_copier_resolves_current_generation_once() {
        let (root, photos) = setup_photo_root("copy-generation");
        let gen_a = photos.join("book_1");
        let gen_b_photos = root.join("gen-b").join("photos");
        let gen_b = gen_b_photos.join("book_1");
        std::fs::create_dir_all(&gen_a).unwrap();
        std::fs::create_dir_all(&gen_b).unwrap();
        std::fs::write(gen_a.join("a.jpg"), b"from-a").unwrap();
        std::fs::write(gen_b.join("a.jpg"), b"from-b").unwrap();
        let mut copier = PhotoCopier::new(&root, 5).unwrap();
        // 构造后切换 CURRENT 不影响本次复制器（固定开始时解析的目录）。
        std::fs::write(root.join(CURRENT_FILE), "gen-b").unwrap();
        let out = copier
            .rewrite_img_json(Some(r#"{"s":["book_1/a.jpg"]}"#))
            .unwrap()
            .unwrap();
        assert_eq!(
            parse_photo_refs(Some(&out)),
            vec!["book_5/a.jpg".to_string()]
        );
        assert_eq!(
            std::fs::read(photos.join("book_5").join("a.jpg")).unwrap(),
            b"from-a".as_slice()
        );
        // 新复制器使用切换后的代目录。
        let mut copier_b = PhotoCopier::new(&root, 6).unwrap();
        let out_b = copier_b
            .rewrite_img_json(Some(r#"{"s":["book_1/a.jpg"]}"#))
            .unwrap()
            .unwrap();
        assert_eq!(
            parse_photo_refs(Some(&out_b)),
            vec!["book_6/a.jpg".to_string()]
        );
        assert_eq!(
            std::fs::read(gen_b_photos.join("book_6").join("a.jpg")).unwrap(),
            b"from-b".as_slice()
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn ensure_current_creates_strict_gen_and_is_idempotent() {
        let root = temp_root("ensure-create");
        std::fs::create_dir_all(&root).unwrap();
        let photos = ensure_current_photos_dir(&root, 12345).unwrap();
        assert_eq!(photos, root.join("gen-12345").join("photos"));
        assert!(photos.is_dir());
        let current = std::fs::read_to_string(root.join(CURRENT_FILE)).unwrap();
        assert_eq!(current, "gen-12345");
        assert!(is_strict_generation_name(&current));
        // 再次调用复用同一代，不新建 -1。
        let again = ensure_current_photos_dir(&root, 12345).unwrap();
        assert_eq!(again, photos);
        assert!(!root.join("gen-12345-1").exists());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn ensure_current_reuses_existing_valid_generation() {
        let root = temp_root("ensure-reuse");
        let photos = root.join("gen-abc").join("photos");
        std::fs::create_dir_all(&photos).unwrap();
        std::fs::write(root.join(CURRENT_FILE), "gen-abc\n").unwrap();
        let got = ensure_current_photos_dir(&root, 999).unwrap();
        assert_eq!(got, photos);
        assert!(!root.join("gen-999").exists());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn ensure_current_rejects_invalid_generation_without_overwriting() {
        let root = temp_root("ensure-invalid");
        std::fs::create_dir_all(root.join("book_1").join("photos")).unwrap();
        std::fs::write(root.join("book_1").join("photos").join("keep.jpg"), b"old").unwrap();
        let too_long = format!("gen-{}", "a".repeat(130));
        for bad in [
            "book_1",
            "gen-1.2",
            "",
            "..",
            "gen-",
            "gen-a/b",
            "GEN-1",
            too_long.as_str(),
        ] {
            std::fs::write(root.join(CURRENT_FILE), bad).unwrap();
            if bad.is_empty() {
                // 防止重载测试机调度抖动跨过空 CURRENT 的残留阈值，使本断言保持确定性。
                let future = std::time::SystemTime::now() + std::time::Duration::from_secs(60);
                std::fs::File::options()
                    .write(true)
                    .open(root.join(CURRENT_FILE))
                    .unwrap()
                    .set_modified(future)
                    .unwrap();
            }
            let err = ensure_current_photos_dir(&root, 777).unwrap_err();
            assert!(
                matches!(err, StorageError::Invalid(ref m) if m.contains("照片代名非法")),
                "bad={bad} err={err:?}"
            );
            assert_eq!(
                std::fs::read_to_string(root.join(CURRENT_FILE)).unwrap(),
                bad
            );
            assert!(!root.join("gen-777").exists());
        }
        assert!(root.join("book_1").join("photos").join("keep.jpg").exists());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn ensure_current_concurrent_same_ms_keeps_winner_intact() {
        use std::sync::{Arc, Barrier};
        let root = temp_root("ensure-concurrent");
        std::fs::create_dir_all(&root).unwrap();
        let barrier = Arc::new(Barrier::new(2));
        let mut handles = Vec::new();
        for i in 0..2 {
            let root = root.clone();
            let barrier = barrier.clone();
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                let photos = ensure_current_photos_dir(&root, 5000).unwrap();
                std::fs::write(photos.join(format!("t{i}.jpg")), b"data").unwrap();
                photos
            }));
        }
        let mut results = Vec::new();
        for handle in handles {
            results.push(handle.join().unwrap());
        }
        assert_eq!(results[0], results[1], "两线程应落到同一 CURRENT 代");
        assert!(results[0].join("t0.jpg").exists());
        assert!(results[0].join("t1.jpg").exists());
        let current = std::fs::read_to_string(root.join(CURRENT_FILE)).unwrap();
        assert!(is_strict_generation_name(&current));
        let gens: Vec<String> = std::fs::read_dir(&root)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|name| name.starts_with("gen-"))
            .collect();
        assert_eq!(gens.len(), 1, "只能留下被 CURRENT 引用的代目录: {gens:?}");
        assert_eq!(gens[0], current);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn ensure_current_recovers_stale_empty_current_and_ignores_orphan_publish_temp() {
        let root = temp_root("ensure-stale-empty");
        std::fs::create_dir_all(&root).unwrap();
        let current_path = root.join(CURRENT_FILE);
        std::fs::write(&current_path, "").unwrap();
        let old = std::time::SystemTime::now() - std::time::Duration::from_secs(5);
        std::fs::File::options()
            .write(true)
            .open(&current_path)
            .unwrap()
            .set_modified(old)
            .unwrap();
        // 模拟旧版本/上次崩溃留下的发布临时文件：不应阻止新发布。
        std::fs::write(root.join(".CURRENT.999999999-0.tmp"), b"gen-old").unwrap();

        let photos = ensure_current_photos_dir(&root, 9100).unwrap();
        assert_eq!(photos, root.join("gen-9100").join("photos"));
        assert!(photos.is_dir());
        let current = std::fs::read_to_string(&current_path).unwrap();
        assert_eq!(current, "gen-9100");
        assert!(is_strict_generation_name(&current));
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn ensure_current_fresh_empty_remains_invalid_and_is_not_removed() {
        let root = temp_root("ensure-fresh-empty");
        std::fs::create_dir_all(&root).unwrap();
        let current_path = root.join(CURRENT_FILE);
        std::fs::write(&current_path, "").unwrap();
        let future = std::time::SystemTime::now() + std::time::Duration::from_secs(60);
        std::fs::File::options()
            .write(true)
            .open(&current_path)
            .unwrap()
            .set_modified(future)
            .unwrap();
        let err = ensure_current_photos_dir(&root, 9200).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("照片代名非法")));
        assert_eq!(std::fs::read_to_string(&current_path).unwrap(), "");
        assert!(!root.join("gen-9200").exists());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn ensure_current_concurrent_publish_keeps_readers_on_complete_values() {
        use std::sync::atomic::{AtomicBool, Ordering as AtomicOrdering};
        use std::sync::{Arc, Barrier};
        let root = temp_root("ensure-reader");
        std::fs::create_dir_all(&root).unwrap();
        let stop = Arc::new(AtomicBool::new(false));
        let reader_root = root.clone();
        let reader_stop = stop.clone();
        let reader = std::thread::spawn(move || {
            while !reader_stop.load(AtomicOrdering::Relaxed) {
                match std::fs::read_to_string(reader_root.join(CURRENT_FILE)) {
                    Ok(text) => assert!(
                        is_strict_generation_name(text.trim()),
                        "读者只能看到完整代名，实际: {text:?}"
                    ),
                    Err(error)
                        if matches!(
                            error.kind(),
                            std::io::ErrorKind::NotFound | std::io::ErrorKind::PermissionDenied
                        ) => {}
                    Err(error) => panic!("读取 CURRENT 失败: {error}"),
                }
            }
        });
        for round in 0..10i64 {
            let _ = std::fs::remove_file(root.join(CURRENT_FILE));
            let now_ms = 10_000 + round;
            let barrier = Arc::new(Barrier::new(2));
            let mut handles = Vec::new();
            for _ in 0..2 {
                let root = root.clone();
                let barrier = barrier.clone();
                handles.push(std::thread::spawn(move || {
                    barrier.wait();
                    ensure_current_photos_dir(&root, now_ms).unwrap()
                }));
            }
            let results: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
            assert_eq!(results[0], results[1]);
            assert_eq!(
                std::fs::read_to_string(root.join(CURRENT_FILE)).unwrap(),
                format!("gen-{now_ms}")
            );
        }
        stop.store(true, AtomicOrdering::Relaxed);
        reader.join().unwrap();
        std::fs::remove_dir_all(&root).ok();
    }

    fn set_mtime(path: &Path, ms: i64) {
        let when = std::time::UNIX_EPOCH + std::time::Duration::from_millis(ms.max(0) as u64);
        std::fs::File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(when)
            .unwrap();
    }

    fn fake_import_name(ch: char) -> String {
        format!("import_{}.jpg", ch.to_string().repeat(64))
    }

    #[test]
    fn prune_import_orphans_only_removes_stale_unreferenced_current_book_files() {
        let conn = crate::testutil::seeded_conn();
        let (root, photos) = setup_photo_root("prune-import");
        let book = insert_book(&conn, "A");
        let other_book = insert_book(&conn, "B");
        let dir = photos.join(format!("book_{book}"));
        std::fs::create_dir_all(&dir).unwrap();
        let now = 1_786_761_000_000i64;
        let old = now - 2 * IMPORT_ORPHAN_MIN_AGE_MS;
        let fresh = now - 10 * 60 * 1000;
        let boundary = now - IMPORT_ORPHAN_MIN_AGE_MS;

        let orphan = write_photo(&dir, &fake_import_name('a'));
        let referenced = write_photo(&dir, &fake_import_name('b'));
        let active = write_photo(&dir, &fake_import_name('c'));
        let fresh_file = write_photo(&dir, &fake_import_name('d'));
        let boundary_file = write_photo(&dir, &fake_import_name('e'));
        let normal = write_photo(&dir, "normal.jpg");
        let other_dir = photos.join(format!("book_{other_book}"));
        let other = write_photo(&other_dir, &fake_import_name('f'));
        for path in [
            &orphan,
            &referenced,
            &active,
            &boundary_file,
            &normal,
            &other,
        ] {
            set_mtime(path, old);
        }
        set_mtime(&boundary_file, boundary);
        set_mtime(&fresh_file, fresh);

        let detail_id = insert_detail_with_photos(
            &conn,
            book,
            &format!(r#"{{"s":["book_{book}/{}"]}}"#, fake_import_name('b')),
        );
        // 软删/回收站引用也必须保护文件。
        conn.execute("UPDATE details SET deleted = 1 WHERE id = ?1", [detail_id])
            .unwrap();

        // staging：1=超龄非活跃（清）、2=超龄活跃（留）、3=未超龄（留）。
        let staging = root.join(IMPORT_STAGING_DIR);
        let mut staged_files = Vec::new();
        for (session, mtime) in [(1, old), (2, old), (3, fresh)] {
            let sdir = staging.join(session.to_string());
            std::fs::create_dir_all(&sdir).unwrap();
            let file = sdir.join("aa.part");
            std::fs::write(&file, b"part").unwrap();
            set_mtime(&file, mtime);
            staged_files.push(file);
        }

        let protection = ImportOrphanProtection {
            active_created_keys: [format!("book_{book}/{}", fake_import_name('c'))]
                .into_iter()
                .collect(),
            active_staging_sessions: [2].into_iter().collect(),
        };
        let removed = prune_import_orphans(&conn, &root, book, now, &protection).unwrap();
        assert_eq!(
            removed, 2,
            "仅删 1 个超龄孤儿 + 1 个超龄非活跃 staging 文件"
        );
        assert!(!orphan.exists(), "超龄无引用 import_* 孤儿应删");
        assert!(referenced.is_file(), "软删行引用保护");
        assert!(active.is_file(), "活跃会话 created_files 保护");
        assert!(fresh_file.is_file(), "过新文件不删");
        assert!(boundary_file.is_file(), "mtime == cutoff 不删");
        assert!(normal.is_file(), "非 import_ 内容寻址文件不删");
        assert!(other.is_file(), "他书文件不删");
        assert!(!staged_files[0].exists(), "超龄非活跃 staging 清理");
        assert!(staged_files[1].exists(), "活跃 staging 不删");
        assert!(staged_files[2].exists(), "未超龄 staging 不删");
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn stage_photo_and_place_staged_atomic_contract() {
        let root = temp_root("stage-place");
        let staging = root.join("staging");
        let bytes = b"\xFF\xD8\xFFstage-photo-bytes".to_vec();
        let sha = crate::tabular_import::sha256_hex(&bytes);
        let mut reader = std::io::Cursor::new(bytes.clone());
        let staged = stage_photo_from_reader(
            &staging,
            &sha,
            "jpg",
            &mut reader,
            u64::try_from(bytes.len()).unwrap(),
        )
        .unwrap();
        assert_eq!(staged.path, staging.join(format!("{sha}.jpg")));
        assert!(staged.path.is_file());
        assert!(!staging.join(format!("{sha}.jpg.part")).exists());
        assert_eq!(std::fs::read(&staged.path).unwrap(), bytes);

        // 哈希不匹配：清理 .part，不产生 staging 内容名。
        let wrong = "0".repeat(64);
        let mut reader = std::io::Cursor::new(b"other".to_vec());
        let err = stage_photo_from_reader(&staging, &wrong, "jpg", &mut reader, 5).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:hash_mismatch"),
            "err={err}"
        );
        assert!(!staging.join(format!("{wrong}.jpg")).exists());
        assert!(!staging.join(format!("{wrong}.jpg.part")).exists());

        // 首次落位为 New，再次同内容落位为 Reused。
        let final_dir = root.join("final");
        let name = format!("import_{sha}.jpg");
        assert_eq!(
            place_staged_atomic(&staged.path, &sha, &final_dir, &name).unwrap(),
            PlaceOutcome::New
        );
        assert!(!staged.path.exists());
        assert_eq!(std::fs::read(final_dir.join(&name)).unwrap(), bytes);

        let mut reader = std::io::Cursor::new(bytes.clone());
        let staged2 = stage_photo_from_reader(
            &staging,
            &sha,
            "jpg",
            &mut reader,
            u64::try_from(bytes.len()).unwrap(),
        )
        .unwrap();
        assert_eq!(
            place_staged_atomic(&staged2.path, &sha, &final_dir, &name).unwrap(),
            PlaceOutcome::Reused
        );
        assert!(final_dir.join(&name).is_file());

        // 同名异内容：拒绝覆盖并返回 photo_storage_error。
        let other = b"\xFF\xD8\xFFdifferent".to_vec();
        let other_sha = crate::tabular_import::sha256_hex(&other);
        let other_len = u64::try_from(other.len()).unwrap();
        let mut reader = std::io::Cursor::new(other);
        let staged3 =
            stage_photo_from_reader(&staging, &other_sha, "jpg", &mut reader, other_len).unwrap();
        let conflict_dir = root.join("conflict");
        std::fs::create_dir_all(&conflict_dir).unwrap();
        std::fs::write(conflict_dir.join("same.jpg"), b"existing-different").unwrap();
        let err =
            place_staged_atomic(&staged3.path, &other_sha, &conflict_dir, "same.jpg").unwrap_err();
        assert!(
            err.to_string()
                .contains("PHOTO_PKG_ERR:photo_storage_error"),
            "err={err}"
        );
        assert_eq!(
            std::fs::read(conflict_dir.join("same.jpg")).unwrap(),
            b"existing-different"
        );
        assert!(
            staged3.path.is_file(),
            "失败不删除 staging（由调用方统一清理）"
        );
        std::fs::remove_dir_all(&root).ok();
    }
}
