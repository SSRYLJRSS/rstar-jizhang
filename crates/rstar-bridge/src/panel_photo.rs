//! 面板照片 staging 校验、确定性落盘与孤儿回收（ADR-0078）。
//!
//! Kotlin 只把压缩后的照片写到 `<filesDir>/panel-photo-stage/<token>/<seq>.jpg`；
//! 最终 `rstar-photos/<CURRENT>/photos/book_<id>/panel_<token>_<seq>.jpg` 只在确认
//! JNI 里创建，并在同一事务写 `details.img_json`。失败时只清理本次新建的文件，
//! 已存在且内容一致的复用文件不删（可能已被其他明细引用）。

#![cfg_attr(not(target_os = "android"), allow(dead_code))]

use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard};

use rstar_storage::StorageError;
use rusqlite::Connection;

/// 单次面板最多携带的照片数（与 Kotlin `PanelPhotoStore.MAX_PANEL_PHOTOS` 一致）。
pub(crate) const MAX_PANEL_PHOTOS: usize = 9;
/// 最终 `img_json` 的总字节上限。
pub(crate) const MAX_PHOTOS_JSON_BYTES: usize = 20_000;
/// 单个 staging 文件的最大字节数。
pub(crate) const MAX_STAGE_BYTES: u64 = 20 * 1024 * 1024;
/// `photosJson` staging 清单的最大字节数。
pub(crate) const MAX_MANIFEST_BYTES: usize = 4096;
/// 孤儿最终文件的最小未引用时长（毫秒）。
pub(crate) const ORPHAN_MIN_AGE_MS: i64 = 10 * 60 * 1000;

/// 进程内串行化面板落盘、确认、清理与孤儿回收，避免并发重试/回收互删文件。
pub(crate) static PANEL_PHOTO_LOCK: Mutex<()> = Mutex::new(());

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// 面板照片错误：参数非法（映射 `PARAM`/Invalid）与存储错误（映射 `STORAGE`）。
#[derive(Debug, thiserror::Error)]
pub(crate) enum PhotoError {
    /// staging 清单 / 最终 key 非法。
    #[error("非法照片参数: {0}")]
    Param(String),
    /// 文件系统或数据库错误。
    #[error(transparent)]
    Storage(#[from] StorageError),
}

/// 把 [`PhotoError`] 映射为 storage 错误（core 校验入口使用）。
pub(crate) fn photo_err_to_storage(error: PhotoError) -> StorageError {
    match error {
        PhotoError::Param(message) => StorageError::Invalid(message),
        PhotoError::Storage(storage) => storage,
    }
}

/// 取面板照片互斥锁（中毒锁直接接管：锁内无共享数据）。
pub(crate) fn lock_panel_photo() -> MutexGuard<'static, ()> {
    PANEL_PHOTO_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// staging 清单中的单张照片身份。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StageRef {
    /// 面板 session token（32 位小写十六进制）。
    pub token: String,
    /// session 内单调序号。
    pub seq: u32,
}

/// [`materialize`] 的结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MaterializedPhotos {
    /// 最终 `{"s":[...]}`；无照片时为空串。
    pub img_json: String,
    /// 本次新建的最终文件（确认失败时清理；复用已有文件不在此列）。
    pub created_files: Vec<PathBuf>,
}

/// 确定性最终照片键：`book_<id>/panel_<token>_<seq>.jpg`（不含时间戳）。
pub(crate) fn final_photo_key(book_id: i64, token: &str, seq: u32) -> String {
    format!("book_{book_id}/panel_{token}_{seq}.jpg")
}

/// JSON 字符串转义（键集合只含安全字符，仍防御式处理）。
fn json_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => out.push(' '),
            c => out.push(c),
        }
    }
    out
}

/// 紧凑编码 `{"s":[...]}`（顺序即入库顺序）。
pub(crate) fn encode_photo_paths(keys: &[String]) -> String {
    let items: Vec<String> = keys
        .iter()
        .map(|k| format!("\"{}\"", json_escape(k)))
        .collect();
    format!("{{\"s\":[{}]}}", items.join(","))
}

/// 宽容解析既有明细的 `img_json`：只取 `s` 字符串数组并保留原顺序。
///
/// 空串返回空列表；找不到合法 `s` 数组返回 `None`（调用方据此拒绝损坏数据）。
pub(crate) fn decode_photo_paths(raw: &str) -> Option<Vec<String>> {
    let text = raw.trim();
    if text.is_empty() {
        return Some(Vec::new());
    }
    let bytes = text.as_bytes();
    let mut search = 0usize;
    while let Some(rel) = text[search..].find("\"s\"") {
        let key_start = search + rel;
        let mut pos = key_start + 3;
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        if pos < bytes.len() && bytes[pos] == b':' {
            pos += 1;
            while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
                pos += 1;
            }
            if pos < bytes.len() && bytes[pos] == b'[' {
                return parse_json_string_array(&text[pos + 1..]);
            }
        }
        search = key_start + 3;
    }
    None
}

/// 解析 JSON 字符串数组（从 `[` 之后开始，遇 `]` 结束）。
fn parse_json_string_array(input: &str) -> Option<Vec<String>> {
    let chars: Vec<char> = input.chars().collect();
    let mut i = 0usize;
    let mut out = Vec::new();
    let skip_ws = |i: &mut usize| {
        while *i < chars.len() && chars[*i].is_whitespace() {
            *i += 1;
        }
    };
    loop {
        skip_ws(&mut i);
        if i >= chars.len() {
            return None;
        }
        if chars[i] == ']' {
            return Some(out);
        }
        if chars[i] != '"' {
            return None;
        }
        i += 1;
        let mut value = String::new();
        let mut closed = false;
        while i < chars.len() {
            let c = chars[i];
            i += 1;
            match c {
                '"' => {
                    closed = true;
                    break;
                }
                '\\' => {
                    if i >= chars.len() {
                        return None;
                    }
                    let esc = chars[i];
                    i += 1;
                    match esc {
                        '"' => value.push('"'),
                        '\\' => value.push('\\'),
                        '/' => value.push('/'),
                        'b' => value.push('\u{0008}'),
                        'f' => value.push('\u{000c}'),
                        'n' => value.push('\n'),
                        'r' => value.push('\r'),
                        't' => value.push('\t'),
                        'u' => {
                            if i + 4 > chars.len() {
                                return None;
                            }
                            let hex: String = chars[i..i + 4].iter().collect();
                            let code = u32::from_str_radix(&hex, 16).ok()?;
                            value.push(char::from_u32(code)?);
                            i += 4;
                        }
                        _ => return None,
                    }
                }
                c if c.is_control() => return None,
                c => value.push(c),
            }
        }
        if !closed {
            return None;
        }
        out.push(value);
        skip_ws(&mut i);
        if i >= chars.len() {
            return None;
        }
        match chars[i] {
            ',' => i += 1,
            ']' => return Some(out),
            _ => return None,
        }
    }
}

/// 严格解析 `{"s":[...]}` 字符串数组（拒绝转义/控制字符/额外键/多余尾随）。
fn parse_strict_s_array(raw: &str) -> Result<Vec<String>, PhotoError> {
    let text = raw.trim();
    let Some(inner) = text
        .strip_prefix("{\"s\":[")
        .and_then(|rest| rest.strip_suffix("]}"))
    else {
        return Err(PhotoError::Param("照片清单格式非法".into()));
    };
    if inner.trim().is_empty() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for part in inner.split(',') {
        let part = part.trim();
        if part.len() < 2 || !part.starts_with('"') || !part.ends_with('"') {
            return Err(PhotoError::Param("照片清单格式非法".into()));
        }
        let value = &part[1..part.len() - 1];
        if value.is_empty()
            || value.contains('"')
            || value.contains('\\')
            || value.chars().any(|c| c.is_control())
        {
            return Err(PhotoError::Param("照片清单格式非法".into()));
        }
        out.push(value.to_string());
    }
    Ok(out)
}

/// 32 位小写十六进制 token。
fn is_valid_token(token: &str) -> bool {
    token.len() == 32
        && token
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// 严格序号：`0` 或 `1`–`9999`，无前导零。
fn parse_seq(raw: &str) -> Option<u32> {
    if raw.is_empty() || raw.len() > 4 || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if raw.len() > 1 && raw.starts_with('0') {
        return None;
    }
    let value: u32 = raw.parse().ok()?;
    (value <= 9999).then_some(value)
}

/// 匹配 `panel_<32hex>_<seq>.jpg`，返回 `(token, seq)`。
fn parse_panel_filename(filename: &str) -> Option<(&str, u32)> {
    let rest = filename.strip_prefix("panel_")?;
    let stem = rest.strip_suffix(".jpg")?;
    let (token, seq_raw) = stem.split_once('_')?;
    if !is_valid_token(token) {
        return None;
    }
    let seq = parse_seq(seq_raw)?;
    Some((token, seq))
}

/// 是否为 [`write_final_atomic`] 落盘中途崩溃留下的隐藏临时文件（`.panel_*.tmp`）。
pub(crate) fn is_panel_temp_filename(filename: &str) -> bool {
    filename.starts_with(".panel_") && filename.ends_with(".tmp")
}

/// 解析 Kotlin 传来的 staging 清单 `photosJson`。
///
/// 空串/null 语义（调用方已把 JNI null 归为空串）与精确 `{"s":[]}` 都视为无照片；
/// 非空时必须是严格 `{"s":["<token>/<seq>.jpg",...]}`，1–9 条、无重复、无路径穿越。
pub(crate) fn parse_stage_manifest(raw: &str) -> Result<Vec<StageRef>, PhotoError> {
    let text = raw.trim();
    if text.is_empty() || text == "{\"s\":[]}" {
        return Ok(Vec::new());
    }
    if text.len() > MAX_MANIFEST_BYTES {
        return Err(PhotoError::Param("照片清单过长".into()));
    }
    let keys = parse_strict_s_array(text)?;
    if keys.is_empty() {
        return Ok(Vec::new());
    }
    if keys.len() > MAX_PANEL_PHOTOS {
        return Err(PhotoError::Param("照片数量超过上限".into()));
    }
    let mut refs = Vec::with_capacity(keys.len());
    for key in keys {
        let Some((token, seq_raw)) = key.split_once('/') else {
            return Err(PhotoError::Param("照片暂存标识非法".into()));
        };
        let Some(seq_text) = seq_raw.strip_suffix(".jpg") else {
            return Err(PhotoError::Param("照片暂存标识非法".into()));
        };
        if !is_valid_token(token) {
            return Err(PhotoError::Param("照片暂存标识非法".into()));
        }
        let Some(seq) = parse_seq(seq_text) else {
            return Err(PhotoError::Param("照片暂存标识非法".into()));
        };
        let stage = StageRef {
            token: token.to_string(),
            seq,
        };
        if refs.contains(&stage) {
            return Err(PhotoError::Param("照片清单存在重复项".into()));
        }
        refs.push(stage);
    }
    Ok(refs)
}

/// 校验 core 收到的最终 `img_json`：只接受 `book_<期望账本id>/panel_<32hex>_<seq>.jpg`。
///
/// `None`/空串/`{"s":[]}` 归一为 `None`；非法形状、跨账本、绝对路径、重复或超长均拒绝。
pub(crate) fn validate_final_photos_json(
    expected_book_id: i64,
    raw: Option<&str>,
) -> Result<Option<String>, PhotoError> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    let text = raw.trim();
    if text.is_empty() || text == "{\"s\":[]}" {
        return Ok(None);
    }
    if text.len() > MAX_PHOTOS_JSON_BYTES {
        return Err(PhotoError::Param("照片数据过长".into()));
    }
    let keys = parse_strict_s_array(text)?;
    if keys.is_empty() {
        return Ok(None);
    }
    if keys.len() > MAX_PANEL_PHOTOS {
        return Err(PhotoError::Param("照片数量超过上限".into()));
    }
    let prefix = format!("book_{expected_book_id}/");
    let mut seen = HashSet::new();
    for key in &keys {
        let Some((_, filename)) = key.split_once('/') else {
            return Err(PhotoError::Param("照片标识非法".into()));
        };
        if !key.starts_with(&prefix) || filename.contains('/') || filename.contains('\\') {
            return Err(PhotoError::Param("照片标识不属于当前账本".into()));
        }
        if parse_panel_filename(filename).is_none() {
            return Err(PhotoError::Param("照片文件名非法".into()));
        }
        if !seen.insert(key.clone()) {
            return Err(PhotoError::Param("照片清单存在重复项".into()));
        }
    }
    Ok(Some(encode_photo_paths(&keys)))
}

/// 写临时文件并原子 rename 到最终目标。
fn write_final_atomic(path: &Path, bytes: &[u8]) -> Result<(), StorageError> {
    let dir = path
        .parent()
        .ok_or_else(|| StorageError::Invalid("照片目标路径缺少父目录".into()))?;
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "photo".to_string());
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = dir.join(format!(".{name}.{}-{seq}.tmp", std::process::id()));
    let result = (|| -> Result<(), StorageError> {
        let mut file = std::fs::File::create(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&tmp, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

/// 只删除本次新建的最终文件（忽略 NotFound）；绝不扫描其他文件。
pub(crate) fn cleanup_created(files: &[PathBuf]) {
    for path in files {
        let _ = std::fs::remove_file(path);
    }
}

/// 把 staging 照片落盘到当前照片代，返回最终 JSON 与本次新建文件列表。
///
/// 调用方须持有恢复读锁与 [`PANEL_PHOTO_LOCK`]；失败时清理本次新建文件，不删 stage。
pub(crate) fn materialize(
    files_dir: &Path,
    expected_book_id: i64,
    stages: &[StageRef],
    now_ms: i64,
) -> Result<MaterializedPhotos, PhotoError> {
    if stages.is_empty() {
        return Ok(MaterializedPhotos {
            img_json: String::new(),
            created_files: Vec::new(),
        });
    }
    if expected_book_id <= 0 {
        return Err(PhotoError::Param("期望账本非法".into()));
    }
    let mut created = Vec::new();
    match materialize_inner(files_dir, expected_book_id, stages, now_ms, &mut created) {
        Ok(img_json) => Ok(MaterializedPhotos {
            img_json,
            created_files: created,
        }),
        Err(error) => {
            cleanup_created(&created);
            Err(error)
        }
    }
}

fn materialize_inner(
    files_dir: &Path,
    expected_book_id: i64,
    stages: &[StageRef],
    now_ms: i64,
    created: &mut Vec<PathBuf>,
) -> Result<String, PhotoError> {
    let mut stage_bytes: Vec<Vec<u8>> = Vec::with_capacity(stages.len());
    for stage in stages {
        if !is_valid_token(&stage.token) {
            return Err(PhotoError::Param("照片暂存标识非法".into()));
        }
        let stage_dir = files_dir.join("panel-photo-stage").join(&stage.token);
        match std::fs::symlink_metadata(&stage_dir) {
            Ok(meta) if meta.file_type().is_dir() && !meta.file_type().is_symlink() => {}
            Ok(_) => return Err(PhotoError::Param("照片暂存目录非法".into())),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Err(PhotoError::Param("照片暂存目录不存在".into()));
            }
            Err(error) => return Err(PhotoError::Storage(error.into())),
        }
        let stage_file = stage_dir.join(format!("{}.jpg", stage.seq));
        let meta = match std::fs::symlink_metadata(&stage_file) {
            Ok(meta) => meta,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Err(PhotoError::Param("照片暂存文件不存在".into()));
            }
            Err(error) => return Err(PhotoError::Storage(error.into())),
        };
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(PhotoError::Param("照片暂存文件不是普通文件".into()));
        }
        if meta.len() == 0 {
            return Err(PhotoError::Param("照片暂存文件为空".into()));
        }
        if meta.len() > MAX_STAGE_BYTES {
            return Err(PhotoError::Param("照片暂存文件过大".into()));
        }
        let bytes = match std::fs::read(&stage_file) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Err(PhotoError::Param("照片暂存文件不存在".into()));
            }
            Err(error) => return Err(PhotoError::Storage(error.into())),
        };
        stage_bytes.push(bytes);
    }
    let photo_root = files_dir.join("rstar-photos");
    let photos_dir = rstar_storage::photo_sync::ensure_current_photos_dir(&photo_root, now_ms)?;
    let book_dir = photos_dir.join(format!("book_{expected_book_id}"));
    match std::fs::symlink_metadata(&book_dir) {
        Ok(meta) if meta.file_type().is_dir() && !meta.file_type().is_symlink() => {}
        Ok(_) => {
            return Err(PhotoError::Storage(StorageError::Invalid(
                "照片账本目录非法".into(),
            )))
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            std::fs::create_dir_all(&book_dir).map_err(|e| PhotoError::Storage(e.into()))?;
        }
        Err(error) => return Err(PhotoError::Storage(error.into())),
    }
    let mut keys = Vec::with_capacity(stages.len());
    for (stage, bytes) in stages.iter().zip(stage_bytes.iter()) {
        let key = final_photo_key(expected_book_id, &stage.token, stage.seq);
        let target = book_dir.join(format!("panel_{}_{}.jpg", stage.token, stage.seq));
        match std::fs::symlink_metadata(&target) {
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.is_file() {
                    return Err(PhotoError::Storage(StorageError::Invalid(
                        "最终照片路径不是普通文件".into(),
                    )));
                }
                let existing = std::fs::read(&target).map_err(|e| PhotoError::Storage(e.into()))?;
                if existing.as_slice() != bytes.as_slice() {
                    return Err(PhotoError::Storage(StorageError::Invalid(
                        "最终照片文件已存在且内容不一致".into(),
                    )));
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                write_final_atomic(&target, bytes)?;
                created.push(target);
            }
            Err(error) => return Err(PhotoError::Storage(error.into())),
        }
        keys.push(key);
    }
    let json = encode_photo_paths(&keys);
    validate_final_photos_json(expected_book_id, Some(&json))?;
    Ok(json)
}

/// 回收当前严格合法代下未被任何明细 `img_json` 引用且 mtime 足够旧的 `panel_*` 文件。
///
/// 供打开面板、确认前与备份导出前调用；持有恢复读锁与面板锁，失败不影响主流程。
/// 面板锁已忙时跳过（不阻塞 `nativePanelData`/备份导出），由下次调用再回收。
pub(crate) fn reclaim_orphan_panel_photos(
    conn: &Connection,
    files_dir: &Path,
    now_ms: i64,
) -> Result<usize, StorageError> {
    let _gate = crate::recovery_gate::try_read()
        .map_err(|_| StorageError::Invalid("恢复进行中，请稍后".into()))?;
    let _lock = match PANEL_PHOTO_LOCK.try_lock() {
        Ok(guard) => guard,
        Err(std::sync::TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        Err(std::sync::TryLockError::WouldBlock) => return Ok(0),
    };
    reclaim_locked(conn, files_dir, now_ms)
}

/// 已持锁版本的孤儿回收（JNI 确认路径直接调用）。
pub(crate) fn reclaim_locked(
    conn: &Connection,
    files_dir: &Path,
    now_ms: i64,
) -> Result<usize, StorageError> {
    let photo_root = files_dir.join("rstar-photos");
    let current = match std::fs::read_to_string(photo_root.join("CURRENT")) {
        Ok(text) => text.trim().to_string(),
        Err(_) => return Ok(0),
    };
    if !rstar_storage::photo_sync::is_strict_generation_name(&current) {
        return Ok(0);
    }
    let photos_dir = photo_root.join(&current).join("photos");
    let refs = referenced_photo_keys(conn)?;
    let mut removed = 0usize;
    let books = match std::fs::read_dir(&photos_dir) {
        Ok(read) => read,
        Err(_) => return Ok(0),
    };
    for book_entry in books.flatten() {
        let Ok(book_meta) = book_entry.file_type() else {
            continue;
        };
        if !book_meta.is_dir() {
            continue;
        }
        let book_name = book_entry.file_name().to_string_lossy().into_owned();
        if !book_name.starts_with("book_") {
            continue;
        }
        if let Ok(meta) = std::fs::symlink_metadata(book_entry.path()) {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                continue;
            }
        } else {
            continue;
        }
        let Ok(files) = std::fs::read_dir(book_entry.path()) else {
            continue;
        };
        for file_entry in files.flatten() {
            let file_name = file_entry.file_name().to_string_lossy().into_owned();
            let is_panel = parse_panel_filename(&file_name).is_some();
            let is_tmp = is_panel_temp_filename(&file_name);
            if !is_panel && !is_tmp {
                continue;
            }
            let path = file_entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_file() {
                continue;
            }
            if is_panel {
                let key = format!("{book_name}/{file_name}");
                if refs.contains(&key) {
                    continue;
                }
            }
            let Some(mtime_ms) = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .and_then(|d| i64::try_from(d.as_millis()).ok())
            else {
                continue;
            };
            if now_ms.saturating_sub(mtime_ms) < ORPHAN_MIN_AGE_MS {
                continue;
            }
            if std::fs::remove_file(&path).is_ok() {
                removed += 1;
            }
        }
    }
    Ok(removed)
}

/// 全部明细（含软删行）引用的照片键集合；解析失败的旧行跳过该行。
fn referenced_photo_keys(conn: &Connection) -> Result<HashSet<String>, StorageError> {
    let mut stmt = conn.prepare("SELECT img_json FROM details")?;
    let rows = stmt.query_map([], |row| row.get::<_, Option<String>>(0))?;
    let mut refs = HashSet::new();
    for row in rows {
        let Some(raw) = row? else { continue };
        if raw.trim().is_empty() {
            continue;
        }
        if let Some(keys) = decode_photo_paths(&raw) {
            refs.extend(keys);
        }
    }
    Ok(refs)
}

/// 面板确认错误：照片阶段（参数/存储）或 core 确认错误。
#[derive(Debug)]
pub(crate) enum ConfirmError<E> {
    /// staging 解析、落盘或回滚失败。
    Photo(PhotoError),
    /// core 确认函数返回的错误（已清理本次新建文件）。
    Core(E),
}

impl ConfirmError<StorageError> {
    /// 映射为 storage 错误（草稿确认路径使用）。
    pub(crate) fn into_storage(self) -> StorageError {
        match self {
            ConfirmError::Photo(error) => photo_err_to_storage(error),
            ConfirmError::Core(error) => error,
        }
    }
}

/// JNI 与宿主单测共用的确认流程：解析 staging 清单 → 回收孤儿 → 落盘 → core 确认。
///
/// 调用方须持有恢复读锁与 [`PANEL_PHOTO_LOCK`]。core 返回错误时清理本次新建的最终文件。
pub(crate) fn run_confirm_with_photos<T, E, F>(
    conn: &Connection,
    files_dir: &Path,
    expected_book_id: i64,
    photos_json: &str,
    now_ms: i64,
    confirm: F,
) -> Result<T, ConfirmError<E>>
where
    F: FnOnce(Option<&str>) -> Result<T, E>,
{
    let stages = parse_stage_manifest(photos_json).map_err(ConfirmError::Photo)?;
    if stages.is_empty() {
        return confirm(None).map_err(ConfirmError::Core);
    }
    let _ = reclaim_locked(conn, files_dir, now_ms);
    let mat =
        materialize(files_dir, expected_book_id, &stages, now_ms).map_err(ConfirmError::Photo)?;
    match confirm(Some(&mat.img_json)) {
        Ok(value) => Ok(value),
        Err(error) => {
            cleanup_created(&mat.created_files);
            Err(ConfirmError::Core(error))
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use rstar_storage::repo::{Detail, DetailRepo};

    fn token() -> String {
        "0123456789abcdef0123456789abcdef".to_string()
    }

    fn temp_files_dir(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "rstar-panel-photo-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_stage(files_dir: &Path, token: &str, seq: u32, bytes: &[u8]) -> PathBuf {
        let dir = files_dir.join("panel-photo-stage").join(token);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(format!("{seq}.jpg"));
        std::fs::write(&path, bytes).unwrap();
        path
    }

    fn manifest(tok: &str, seqs: &[u32]) -> String {
        let items: Vec<String> = seqs
            .iter()
            .map(|seq| format!("\"{tok}/{seq}.jpg\""))
            .collect();
        format!("{{\"s\":[{}]}}", items.join(","))
    }

    #[test]
    fn parse_stage_manifest_accepts_empty_and_valid_up_to_nine() {
        assert!(parse_stage_manifest("").unwrap().is_empty());
        assert!(parse_stage_manifest("   ").unwrap().is_empty());
        assert!(parse_stage_manifest("{\"s\":[]}").unwrap().is_empty());
        let tok = token();
        let refs = parse_stage_manifest(&manifest(&tok, &[0, 1, 9])).unwrap();
        assert_eq!(refs.len(), 3);
        assert_eq!(
            refs[0],
            StageRef {
                token: tok.clone(),
                seq: 0
            }
        );
        assert_eq!(refs[2].seq, 9);
        let nine: Vec<u32> = (0..9).collect();
        assert_eq!(
            parse_stage_manifest(&manifest(&tok, &nine)).unwrap().len(),
            9
        );
    }

    #[test]
    fn parse_stage_manifest_rejects_bad_shapes_and_traversal() {
        let tok = token();
        let too_many: Vec<u32> = (0..10).collect();
        let cases = vec![
            manifest(&tok, &too_many),
            format!("{{\"s\":[\"{}/01.jpg\"]}}", tok),
            format!("{{\"s\":[\"{}/-1.jpg\"]}}", tok),
            format!("{{\"s\":[\"../{}/0.jpg\"]}}", tok),
            format!("{{\"s\":[\"{}/../0.jpg\"]}}", tok),
            format!("{{\"s\":[\"{}/0.jpg\"]}}", tok.to_uppercase()),
            format!("{{\"s\":[\"{}/0.jpg\",\"{}/0.jpg\"]}}", tok, tok),
            format!("{{\"s\":[\"rstar-photos/book_1/{}/0.jpg\"]}}", tok),
            format!("{{\"s\":[\"{}/0.jpg\"]}}", "z".repeat(32)),
            format!("{{\"s\":[\"{}/0.jpeg\"]}}", tok),
            format!("{{\"s\":[\"{}/0.jpg\"],\"extra\":1}}", tok),
            format!("{{\"s\":[\"{}/0.jpg\"]}} trailing", tok),
            format!("{{\"s\":[\"{}\"]}}", "a".repeat(3000)),
            "{\"s\":[\"\\\"x\\\"\"]}".to_string(),
        ];
        for raw in cases {
            let err = parse_stage_manifest(&raw).unwrap_err();
            assert!(matches!(err, PhotoError::Param(_)), "raw={raw} err={err:?}");
        }
    }

    #[test]
    fn encode_decode_photo_paths_roundtrip_and_escape() {
        let keys = vec![
            "book_1/a.jpg".to_string(),
            "book_1/b \"x\".jpg".to_string(),
            "rstar-photos/book_2/c\\d.png".to_string(),
        ];
        let encoded = encode_photo_paths(&keys);
        assert!(encoded.starts_with("{\"s\":["));
        assert_eq!(decode_photo_paths(&encoded).unwrap(), keys);
        assert_eq!(decode_photo_paths("").unwrap(), Vec::<String>::new());
        assert_eq!(
            decode_photo_paths("{\"other\":[1],\"s\":[\"a.jpg\",\"b.jpg\"]}").unwrap(),
            vec!["a.jpg".to_string(), "b.jpg".to_string()]
        );
        assert!(decode_photo_paths("not json").is_none());
    }

    #[test]
    fn validate_final_photos_json_enforces_book_and_panel_filename() {
        let tok = token();
        let key = final_photo_key(1, &tok, 2);
        assert_eq!(key, format!("book_1/panel_{tok}_2.jpg"));
        let raw = format!("{{\"s\":[\"{key}\"]}}");
        let ok = validate_final_photos_json(1, Some(&raw)).unwrap().unwrap();
        assert_eq!(ok, raw);
        assert_eq!(validate_final_photos_json(1, None).unwrap(), None);
        assert_eq!(validate_final_photos_json(1, Some("")).unwrap(), None);
        assert_eq!(
            validate_final_photos_json(1, Some("{\"s\":[]}")).unwrap(),
            None
        );
        for bad in [
            format!("{{\"s\":[\"book_2/panel_{tok}_2.jpg\"]}}"),
            format!("{{\"s\":[\"/abs/book_1/panel_{tok}_2.jpg\"]}}"),
            format!("{{\"s\":[\"rstar-photos/book_1/panel_{tok}_2.jpg\"]}}"),
            format!("{{\"s\":[\"book_1/random_{tok}_2.jpg\"]}}"),
            format!("{{\"s\":[\"book_1/panel_{tok}_2.jpg\",\"book_1/panel_{tok}_2.jpg\"]}}"),
            format!("{{\"s\":[\"book_1/sub/panel_{tok}_2.jpg\"]}}"),
            format!("{{\"s\":[\"book_1/panel_{}_2.jpg\"]}}", "Z".repeat(32)),
        ] {
            let err = validate_final_photos_json(1, Some(&bad)).unwrap_err();
            assert!(matches!(err, PhotoError::Param(_)), "bad={bad} err={err:?}");
        }
        let ten: Vec<String> = (0..10)
            .map(|i| format!("\"book_1/panel_{tok}_{i}.jpg\""))
            .collect();
        let over = format!("{{\"s\":[{}]}}", ten.join(","));
        assert!(matches!(
            validate_final_photos_json(1, Some(&over)),
            Err(PhotoError::Param(_))
        ));
    }

    #[test]
    fn final_photo_key_is_deterministic_without_clock() {
        let tok = token();
        assert_eq!(final_photo_key(1, &tok, 3), final_photo_key(1, &tok, 3));
        assert!(!final_photo_key(1, &tok, 3).contains("1760"));
    }

    #[test]
    fn materialize_writes_deterministic_files_reuses_and_rejects_conflict() {
        let files_dir = temp_files_dir("materialize");
        let tok = token();
        write_stage(&files_dir, &tok, 0, b"aaa");
        write_stage(&files_dir, &tok, 1, b"bbb");
        let stages = parse_stage_manifest(&manifest(&tok, &[0, 1])).unwrap();
        let first = materialize(&files_dir, 1, &stages, 1000).unwrap();
        assert_eq!(
            first.img_json,
            format!("{{\"s\":[\"book_1/panel_{tok}_0.jpg\",\"book_1/panel_{tok}_1.jpg\"]}}")
        );
        assert_eq!(first.created_files.len(), 2);
        let current = std::fs::read_to_string(files_dir.join("rstar-photos/CURRENT")).unwrap();
        assert_eq!(current, "gen-1000");
        for file in &first.created_files {
            assert!(file.is_file());
        }
        // 同一 stage 再次 materialize：复用既有文件，不覆盖、不计入 created_files。
        let second = materialize(&files_dir, 1, &stages, 2000).unwrap();
        assert_eq!(second.img_json, first.img_json);
        assert!(second.created_files.is_empty());
        assert_eq!(
            std::fs::read_to_string(
                files_dir
                    .join("rstar-photos/gen-1000/photos/book_1")
                    .join(format!("panel_{tok}_0.jpg"))
            )
            .unwrap(),
            "aaa"
        );
        // 内容不同：报错且不覆盖已有文件。
        write_stage(&files_dir, &tok, 0, b"zzz");
        let err = materialize(&files_dir, 1, &stages, 3000).unwrap_err();
        assert!(matches!(err, PhotoError::Storage(StorageError::Invalid(_))));
        assert_eq!(
            std::fs::read_to_string(
                files_dir
                    .join("rstar-photos/gen-1000/photos/book_1")
                    .join(format!("panel_{tok}_0.jpg"))
            )
            .unwrap(),
            "aaa"
        );
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn materialize_rejects_missing_empty_symlink_and_cleans_partial_on_error() {
        let files_dir = temp_files_dir("materialize-bad");
        let tok = token();
        // 缺失
        let stages = parse_stage_manifest(&manifest(&tok, &[0])).unwrap();
        assert!(matches!(
            materialize(&files_dir, 1, &stages, 1000),
            Err(PhotoError::Param(_))
        ));
        // 空文件
        write_stage(&files_dir, &tok, 0, b"");
        assert!(matches!(
            materialize(&files_dir, 1, &stages, 1000),
            Err(PhotoError::Param(_))
        ));
        // 第一张成功、第二张缺失：清理第一张新建文件，不删 stage。
        write_stage(&files_dir, &tok, 0, b"ok");
        let two = parse_stage_manifest(&manifest(&tok, &[0, 1])).unwrap();
        assert!(matches!(
            materialize(&files_dir, 1, &two, 1000),
            Err(PhotoError::Param(_))
        ));
        let book_dir = files_dir.join("rstar-photos/gen-1000/photos/book_1");
        assert!(!book_dir.join(format!("panel_{tok}_0.jpg")).exists());
        assert!(files_dir
            .join("panel-photo-stage")
            .join(&tok)
            .join("0.jpg")
            .exists());
        #[cfg(unix)]
        {
            let stage = write_stage(&files_dir, &tok, 2, b"x");
            let link = files_dir.join("panel-photo-stage").join(&tok).join("3.jpg");
            std::os::unix::fs::symlink(&stage, &link).unwrap();
            let one = parse_stage_manifest(&manifest(&tok, &[3])).unwrap();
            assert!(matches!(
                materialize(&files_dir, 1, &one, 4000),
                Err(PhotoError::Param(_))
            ));
        }
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn materialize_rejects_cross_book_and_zero_book() {
        let files_dir = temp_files_dir("materialize-book");
        let tok = token();
        write_stage(&files_dir, &tok, 0, b"a");
        let stages = parse_stage_manifest(&manifest(&tok, &[0])).unwrap();
        assert!(matches!(
            materialize(&files_dir, 0, &stages, 1000),
            Err(PhotoError::Param(_))
        ));
        let out = materialize(&files_dir, 7, &stages, 1000).unwrap();
        assert!(out.img_json.contains("book_7/panel_"));
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn reclaim_deletes_old_unreferenced_and_keeps_referenced_soft_deleted_and_others() {
        let conn = rstar_storage::open_memory().unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        let files_dir = temp_files_dir("reclaim");
        let photo_root = files_dir.join("rstar-photos");
        let gen_photos = photo_root.join("gen-1000/photos");
        let book_dir = gen_photos.join("book_1");
        std::fs::create_dir_all(&book_dir).unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-1000").unwrap();

        let now = 10_000_000i64;
        let old =
            std::time::UNIX_EPOCH + std::time::Duration::from_millis((now - 20 * 60 * 1000) as u64);
        let set_old = |path: &Path| {
            let file = std::fs::File::options().write(true).open(path).unwrap();
            file.set_modified(old).unwrap();
        };

        let tok = token();
        let orphan = book_dir.join(format!("panel_{tok}_0.jpg"));
        let referenced = book_dir.join(format!("panel_{tok}_1.jpg"));
        let soft_deleted = book_dir.join(format!("panel_{tok}_2.jpg"));
        let fresh = book_dir.join(format!("panel_{tok}_3.jpg"));
        let other = book_dir.join("not_panel_x.jpg");
        let other_gen =
            photo_root.join("gen-2000/photos/book_1/panel_0123456789abcdef0123456789abcdef_0.jpg");
        for path in [
            &orphan,
            &referenced,
            &soft_deleted,
            &fresh,
            &other,
            &other_gen,
        ] {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, b"x").unwrap();
        }
        for path in [&orphan, &referenced, &soft_deleted, &other, &other_gen] {
            set_old(path);
        }
        // 引用行（含一条软删行）。
        let book_id = rstar_storage::seed::DEFAULT_BOOK_ID;
        let _detail_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id,
                detail_type: 0,
                time_ms: 1,
                amount_cents: 1,
                currency_id: 0,
                currency_rate_x1000: 1000,
                img_json: Some(format!("{{\"s\":[\"book_1/panel_{tok}_1.jpg\"]}}")),
                last_update_ms: 1,
                ..Default::default()
            })
            .unwrap();
        let soft_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id,
                detail_type: 0,
                time_ms: 1,
                amount_cents: 1,
                currency_id: 0,
                currency_rate_x1000: 1000,
                img_json: Some(format!("{{\"s\":[\"book_1/panel_{tok}_2.jpg\"]}}")),
                last_update_ms: 1,
                ..Default::default()
            })
            .unwrap();
        conn.execute("UPDATE details SET deleted = 1 WHERE id = ?1", [soft_id])
            .unwrap();
        let removed = {
            let _lock = lock_panel_photo();
            reclaim_locked(&conn, &files_dir, now).unwrap()
        };
        assert_eq!(removed, 1);
        assert!(!orphan.exists());
        assert!(referenced.exists());
        assert!(soft_deleted.exists());
        assert!(fresh.exists(), "mtime 未达 10 分钟阈值的不删");
        assert!(other.exists());
        assert!(other_gen.exists(), "其它代不动");
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn reclaim_skips_when_current_invalid() {
        let conn = rstar_storage::open_memory().unwrap();
        let files_dir = temp_files_dir("reclaim-invalid");
        std::fs::create_dir_all(files_dir.join("rstar-photos/gen-1/photos/book_1")).unwrap();
        std::fs::write(files_dir.join("rstar-photos/CURRENT"), "book_1").unwrap();
        let tok = token();
        let path = files_dir
            .join("rstar-photos/gen-1/photos/book_1")
            .join(format!("panel_{tok}_0.jpg"));
        std::fs::write(&path, b"x").unwrap();
        assert_eq!(
            {
                let _lock = lock_panel_photo();
                reclaim_locked(&conn, &files_dir, 100_000_000).unwrap()
            },
            0
        );
        assert!(path.exists());
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn materialize_concurrent_same_stage_yields_one_file_under_panel_lock() {
        use std::sync::{Arc, Barrier};
        let files_dir = temp_files_dir("materialize-concurrent");
        let tok = token();
        write_stage(&files_dir, &tok, 0, b"same-bytes");
        let stages = Arc::new(parse_stage_manifest(&manifest(&tok, &[0])).unwrap());
        let barrier = Arc::new(Barrier::new(2));
        let mut handles = Vec::new();
        for _ in 0..2 {
            let files_dir = files_dir.clone();
            let stages = stages.clone();
            let barrier = barrier.clone();
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                let _lock = lock_panel_photo();
                materialize(&files_dir, 1, &stages, 1000).unwrap()
            }));
        }
        let results: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
        assert_eq!(results[0].img_json, results[1].img_json);
        let created_total: usize = results.iter().map(|r| r.created_files.len()).sum();
        assert_eq!(created_total, 1, "并发确认只能新建一次最终文件");
        let target = files_dir
            .join("rstar-photos/gen-1000/photos/book_1")
            .join(format!("panel_{tok}_0.jpg"));
        assert_eq!(std::fs::read(&target).unwrap(), b"same-bytes");
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn run_confirm_with_photos_retry_reuses_file_and_cleans_only_created_on_error() {
        let conn = rstar_storage::open_memory().unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        let files_dir = temp_files_dir("run-confirm");
        let tok = token();
        write_stage(&files_dir, &tok, 0, b"jpeg-bytes");
        let manifest = manifest(&tok, &[0]);
        // 第一次确认失败（核心返回 Invalid）：清理新建最终文件。
        let err = run_confirm_with_photos(
            &conn,
            &files_dir,
            1,
            &manifest,
            1000,
            |photos| -> Result<(), StorageError> {
                assert!(photos.is_some());
                Err(StorageError::Invalid("boom".into()))
            },
        )
        .unwrap_err();
        assert!(matches!(err, ConfirmError::Core(StorageError::Invalid(_))));
        let target = files_dir
            .join("rstar-photos/gen-1000/photos/book_1")
            .join(format!("panel_{tok}_0.jpg"));
        assert!(!target.exists());
        // 第二次成功：落盘并保留。
        let got = run_confirm_with_photos(
            &conn,
            &files_dir,
            1,
            &manifest,
            1000,
            |photos| -> Result<String, StorageError> { Ok(photos.unwrap().to_string()) },
        )
        .unwrap();
        assert!(got.contains(&format!("panel_{tok}_0.jpg")));
        assert!(target.is_file());
        // 第三次重试复用同一文件、内容不变。
        let again = run_confirm_with_photos(
            &conn,
            &files_dir,
            1,
            &manifest,
            2000,
            |photos| -> Result<String, StorageError> { Ok(photos.unwrap().to_string()) },
        )
        .unwrap();
        assert_eq!(again, got);
        assert_eq!(std::fs::read(&target).unwrap(), b"jpeg-bytes");
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn reclaim_cleans_old_panel_temp_and_keeps_non_regular_entries() {
        let conn = rstar_storage::open_memory().unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        let files_dir = temp_files_dir("reclaim-temp");
        let photo_root = files_dir.join("rstar-photos");
        let book_dir = photo_root.join("gen-1000/photos/book_1");
        std::fs::create_dir_all(&book_dir).unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-1000").unwrap();
        let now = 10_000_000i64;
        let old =
            std::time::UNIX_EPOCH + std::time::Duration::from_millis((now - 20 * 60 * 1000) as u64);
        let set_old = |path: &Path| {
            let file = std::fs::File::options().write(true).open(path).unwrap();
            file.set_modified(old).unwrap();
        };
        let tok = token();
        let old_tmp = book_dir.join(format!(".panel_{tok}_0.jpg.123-0.tmp"));
        let fresh_tmp = book_dir.join(format!(".panel_{tok}_1.jpg.123-1.tmp"));
        let other_tmp = book_dir.join(".other.tmp");
        let dir_as_panel = book_dir.join(format!("panel_{tok}_2.jpg"));
        for path in [&old_tmp, &fresh_tmp, &other_tmp] {
            std::fs::write(path, b"x").unwrap();
        }
        std::fs::create_dir(&dir_as_panel).unwrap();
        set_old(&old_tmp);
        set_old(&other_tmp);
        #[cfg(unix)]
        let (symlink, symlink_target) = {
            let target = book_dir.join(format!("panel_{tok}_3.jpg"));
            std::fs::write(&target, b"real-target").unwrap();
            let link = book_dir.join(format!(".panel_{tok}_4.jpg.123-4.tmp"));
            std::os::unix::fs::symlink(&target, &link).unwrap();
            (link, target)
        };
        let removed = {
            let _lock = lock_panel_photo();
            reclaim_locked(&conn, &files_dir, now).unwrap()
        };
        assert_eq!(removed, 1);
        assert!(!old_tmp.exists(), "旧 .panel_*.tmp 应回收");
        assert!(fresh_tmp.exists(), "未到阈值的 .panel_*.tmp 不删");
        assert!(other_tmp.exists(), "非 .panel_*.tmp 文件不碰");
        assert!(dir_as_panel.is_dir(), "非普通文件（目录）不删");
        #[cfg(unix)]
        {
            assert!(
                std::fs::symlink_metadata(&symlink).is_ok(),
                "符号链接本身不删（不跟随目标）"
            );
            assert_eq!(std::fs::read(&symlink_target).unwrap(), b"real-target");
        }
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn reclaim_skips_without_blocking_when_panel_lock_busy() {
        let files_dir = temp_files_dir("reclaim-busy");
        let photo_root = files_dir.join("rstar-photos");
        let book_dir = photo_root.join("gen-1000/photos/book_1");
        std::fs::create_dir_all(&book_dir).unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-1000").unwrap();
        let now = 10_000_000i64;
        let old =
            std::time::UNIX_EPOCH + std::time::Duration::from_millis((now - 20 * 60 * 1000) as u64);
        let old_tmp = book_dir.join(format!(".panel_{}_0.jpg.1-0.tmp", token()));
        std::fs::write(&old_tmp, b"x").unwrap();
        std::fs::File::options()
            .write(true)
            .open(&old_tmp)
            .unwrap()
            .set_modified(old)
            .unwrap();

        let guard = lock_panel_photo();
        let files_for_thread = files_dir.clone();
        let (tx, rx) = std::sync::mpsc::channel();
        let handle = std::thread::spawn(move || {
            let conn = rstar_storage::open_memory().unwrap();
            let result = reclaim_orphan_panel_photos(&conn, &files_for_thread, now);
            tx.send(result.map_err(|e| e.to_string())).unwrap();
        });
        let got = rx
            .recv_timeout(std::time::Duration::from_secs(2))
            .expect("面板锁忙时 reclaim 应跳过而不是阻塞");
        assert_eq!(got.unwrap(), 0);
        handle.join().unwrap();
        drop(guard);
        assert!(old_tmp.exists(), "跳过时不删除文件");
        let conn = rstar_storage::open_memory().unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        // 锁释放后下次回收仍可清理（空明细下该临时文件必为孤儿）。
        let removed = {
            let _lock = lock_panel_photo();
            reclaim_locked(&conn, &files_dir, now).unwrap()
        };
        assert_eq!(removed, 1);
        assert!(!old_tmp.exists());
        std::fs::remove_dir_all(&files_dir).ok();
    }
}
