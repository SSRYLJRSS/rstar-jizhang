//! 来源优先偏好文件 `source_priority.json` 读写（ADR-0100 覆盖层）。
//!
//! 设备本地文件 `<rules_dir>/source_priority.json`，不进入 `auto_overrides.ini`、
//! 不进入订阅 wrapper，也不进入 `.rstar` 备份。格式固定为
//! `{"schema":1,"preferred":{"<pkg_key>":"<pack_id>"}}`，单文件 ≤ 64 KiB；
//! 读取遇到损坏/超限/schema 不符/非法 key 或 pack id 时整体忽略（回落自动顺序）
//! 并返回非阻断 warning；写入使用同目录临时文件 + 原子替换。未知字段读取时忽略，
//! 下次写入不保留（无运行语义）。

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::SystemTime;

use rstar_autoparse::source_priority::{is_valid_pack_id, is_valid_pkg_key};
use rstar_autoparse::v1json::{self, JsonValue};

/// 来源偏好文件大小上限（UTF-8 字节）。
pub const MAX_SOURCE_PRIORITY_BYTES: usize = 64 * 1024;

/// 文件名。
pub const SOURCE_PRIORITY_FILE: &str = "source_priority.json";

static SOURCE_PRIORITY_WRITE_LOCK: Mutex<()> = Mutex::new(());
static SOURCE_PRIORITY_CACHE: Mutex<Option<SourcePriorityCache>> = Mutex::new(None);
static SOURCE_PRIORITY_GEN: AtomicU64 = AtomicU64::new(0);
static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

#[cfg(test)]
thread_local! {
    static DISK_READ_COUNT: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

struct SourcePriorityCache {
    path: PathBuf,
    exists: bool,
    mtime: Option<SystemTime>,
    len: u64,
    load: SourcePriorityLoad,
}

fn lock_writes() -> std::sync::MutexGuard<'static, ()> {
    match SOURCE_PRIORITY_WRITE_LOCK.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

fn lock_cache() -> std::sync::MutexGuard<'static, Option<SourcePriorityCache>> {
    match SOURCE_PRIORITY_CACHE.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// 清来源优先偏好缓存（写入或规则缓存整体失效后调用）。
pub fn clear_source_priority_cache() {
    SOURCE_PRIORITY_GEN.fetch_add(1, Ordering::SeqCst);
    *lock_cache() = None;
}

/// 加载结果：`preferred` 已按 key 字典序排序；`warnings` 仅稳定码。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SourcePriorityLoad {
    /// 有效的 `(pkg_key, pack_id)` 列表；文件无效时为空。
    pub preferred: Vec<(String, String)>,
    /// 非阻断 warning 稳定码列表。
    pub warnings: Vec<String>,
}

/// 内部偏好文件路径。
pub fn source_priority_path(rules_dir: &Path) -> PathBuf {
    rules_dir.join(SOURCE_PRIORITY_FILE)
}

fn push_json_string(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write as _;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn serialize_preferred(preferred: &[(String, String)]) -> String {
    let mut out = String::from("{\"schema\":1,\"preferred\":{");
    for (index, (pkg_key, pack_id)) in preferred.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        push_json_string(&mut out, pkg_key);
        out.push(':');
        push_json_string(&mut out, pack_id);
    }
    out.push_str("}}");
    out
}

fn parse_preferred_bytes(bytes: &[u8]) -> Result<Vec<(String, String)>, &'static str> {
    if bytes.len() > MAX_SOURCE_PRIORITY_BYTES {
        return Err("source_priority_too_large");
    }
    let value = v1json::parse_raw(bytes, MAX_SOURCE_PRIORITY_BYTES)
        .map_err(|_| "source_priority_invalid_json")?;
    if !matches!(value, JsonValue::Object(_)) {
        return Err("source_priority_invalid_json");
    }
    match value.get("schema").and_then(JsonValue::as_i64) {
        Some(1) => {}
        _ => return Err("source_priority_unsupported_schema"),
    }
    let preferred_value = value
        .get("preferred")
        .ok_or("source_priority_invalid_json")?;
    let JsonValue::Object(entries) = preferred_value else {
        return Err("source_priority_invalid_json");
    };
    let mut preferred: Vec<(String, String)> = Vec::with_capacity(entries.len());
    for (key, value) in entries {
        if !is_valid_pkg_key(key) {
            return Err("source_priority_invalid_key");
        }
        let Some(pack_id) = value.as_str() else {
            return Err("source_priority_invalid_pack_id");
        };
        if !is_valid_pack_id(pack_id) {
            return Err("source_priority_invalid_pack_id");
        }
        preferred.push((key.clone(), pack_id.to_string()));
    }
    preferred.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    Ok(preferred)
}

fn read_source_priority_uncached(path: &Path) -> SourcePriorityLoad {
    #[cfg(test)]
    DISK_READ_COUNT.with(|c| c.set(c.get() + 1));
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return SourcePriorityLoad::default()
        }
        Err(_) => {
            return SourcePriorityLoad {
                preferred: Vec::new(),
                warnings: vec!["source_priority_storage_error".to_string()],
            }
        }
    };
    match parse_preferred_bytes(&bytes) {
        Ok(preferred) => SourcePriorityLoad {
            preferred,
            warnings: Vec::new(),
        },
        Err(code) => SourcePriorityLoad {
            preferred: Vec::new(),
            warnings: vec![code.to_string()],
        },
    }
}

/// 读取并校验偏好文件（按路径/存在性/mtime/长度缓存）；缺失返回空偏好无 warning。
pub fn load_source_priority(rules_dir: &Path) -> SourcePriorityLoad {
    let path = source_priority_path(rules_dir);
    let gen_before = SOURCE_PRIORITY_GEN.load(Ordering::SeqCst);
    let meta = std::fs::metadata(&path).ok();
    let exists = meta.is_some();
    let mtime = meta.as_ref().and_then(|m| m.modified().ok());
    let len = meta.as_ref().map(|m| m.len()).unwrap_or(0);
    {
        let guard = lock_cache();
        if let Some(cache) = guard.as_ref() {
            if cache.path == path
                && cache.exists == exists
                && cache.mtime == mtime
                && cache.len == len
            {
                return cache.load.clone();
            }
        }
    }
    let load = read_source_priority_uncached(&path);
    if SOURCE_PRIORITY_GEN.load(Ordering::SeqCst) == gen_before {
        *lock_cache() = Some(SourcePriorityCache {
            path,
            exists,
            mtime,
            len,
            load: load.clone(),
        });
    }
    load
}

fn replace_file_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|_| "storage_error".to_string())?;
    }
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| "storage_error".to_string())?;
    let seq = TEMP_SEQ.fetch_add(1, Ordering::SeqCst);
    let pid = std::process::id();
    let tmp = path.with_file_name(format!(".{file_name}.{pid}.{seq}.tmp"));
    let bak = path.with_file_name(format!(".{file_name}.{pid}.{seq}.bak"));
    {
        use std::io::Write;
        let mut file = std::fs::File::create(&tmp).map_err(|_| "storage_error".to_string())?;
        file.write_all(bytes)
            .map_err(|_| "storage_error".to_string())?;
        file.sync_all().map_err(|_| "storage_error".to_string())?;
    }
    if path.exists() {
        let _ = std::fs::remove_file(&bak);
        std::fs::rename(path, &bak).map_err(|_| "storage_error".to_string())?;
        if std::fs::rename(&tmp, path).is_err() {
            let _ = std::fs::rename(&bak, path);
            let _ = std::fs::remove_file(&tmp);
            return Err("storage_error".to_string());
        }
        let _ = std::fs::remove_file(&bak);
    } else if std::fs::rename(&tmp, path).is_err() {
        let _ = std::fs::remove_file(&tmp);
        return Err("storage_error".to_string());
    }
    Ok(())
}

fn save_source_priority_unlocked(
    rules_dir: &Path,
    mut preferred: Vec<(String, String)>,
) -> Result<SourcePriorityLoad, String> {
    preferred.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    accept_valid_preferred(&preferred)?;
    let text = serialize_preferred(&preferred);
    if text.len() > MAX_SOURCE_PRIORITY_BYTES {
        return Err("file_too_large".to_string());
    }
    let path = source_priority_path(rules_dir);
    replace_file_atomic(&path, text.as_bytes())?;
    let read_back = std::fs::read(&path).map_err(|_| "storage_error".to_string())?;
    let parsed = parse_preferred_bytes(&read_back).map_err(str::to_string)?;
    if parsed != preferred {
        return Err("storage_error".to_string());
    }
    clear_source_priority_cache();
    Ok(SourcePriorityLoad {
        preferred,
        warnings: Vec::new(),
    })
}

/// 写入规范化偏好（`preferred` 内部排序后加锁原子替换，并失效读缓存）。
pub fn save_source_priority(
    rules_dir: &Path,
    preferred: Vec<(String, String)>,
) -> Result<SourcePriorityLoad, String> {
    let _write_guard = lock_writes();
    save_source_priority_unlocked(rules_dir, preferred)
}

fn accept_valid_preferred(preferred: &[(String, String)]) -> Result<(), String> {
    for (key, pack_id) in preferred {
        if !is_valid_pkg_key(key) {
            return Err("invalid_pkg_key".to_string());
        }
        if !is_valid_pack_id(pack_id) {
            return Err("invalid_pack_id".to_string());
        }
    }
    Ok(())
}

/// 读取偏好（API 用）。
pub fn get_source_priority(rules_dir: &Path) -> SourcePriorityLoad {
    load_source_priority(rules_dir)
}

/// 设置或清除单个 `pkg_key` 的优先 pack id（`None` 删除该 key）。
pub fn set_source_preference(
    rules_dir: &Path,
    pkg_key: &str,
    pack_id: Option<&str>,
) -> Result<SourcePriorityLoad, String> {
    if !is_valid_pkg_key(pkg_key) {
        return Err("invalid_pkg_key".to_string());
    }
    if let Some(pack_id) = pack_id {
        if !is_valid_pack_id(pack_id) {
            return Err("invalid_pack_id".to_string());
        }
    }
    let _write_guard = lock_writes();
    let path = source_priority_path(rules_dir);
    let current = read_source_priority_uncached(&path);
    // 损坏/非法文件按整体忽略处理；本次写入覆盖为干净规范文件。
    let mut preferred = current.preferred;
    preferred.retain(|(key, _)| key != pkg_key);
    if let Some(pack_id) = pack_id {
        preferred.push((pkg_key.to_string(), pack_id.to_string()));
    }
    save_source_priority_unlocked(rules_dir, preferred)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_dir(label: &str) -> PathBuf {
        let n = SEQ.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!(
            "rstar-source-priority-test-{}-{}-{}",
            std::process::id(),
            label,
            n
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn missing_file_empty_no_warning() {
        let dir = temp_dir("missing");
        let load = load_source_priority(&dir);
        assert!(load.preferred.is_empty());
        assert!(load.warnings.is_empty());
    }

    #[test]
    fn canonical_write_roundtrip_and_remove_key() {
        let dir = temp_dir("roundtrip");
        let load = set_source_preference(&dir, "com.example.pay", Some("pack.example")).unwrap();
        assert_eq!(
            load.preferred,
            vec![("com.example.pay".to_string(), "pack.example".to_string())]
        );
        let text = std::fs::read_to_string(source_priority_path(&dir)).unwrap();
        assert_eq!(
            text,
            r#"{"schema":1,"preferred":{"com.example.pay":"pack.example"}}"#
        );
        let load = set_source_preference(&dir, "com.example.pay", None).unwrap();
        assert!(load.preferred.is_empty());
        assert_eq!(
            std::fs::read_to_string(source_priority_path(&dir)).unwrap(),
            r#"{"schema":1,"preferred":{}}"#
        );
    }

    #[test]
    fn corrupt_oversize_invalid_key_and_pack_id_fallback_with_warning() {
        let dir = temp_dir("corrupt");
        let path = source_priority_path(&dir);
        for (bytes, code) in [
            (b"{bad".as_slice(), "source_priority_invalid_json"),
            (
                b"{\"schema\":2,\"preferred\":{}}".as_slice(),
                "source_priority_unsupported_schema",
            ),
            (
                b"{\"schema\":1,\"preferred\":{\"com..bad\":\"a\"}}".as_slice(),
                "source_priority_invalid_key",
            ),
            (
                b"{\"schema\":1,\"preferred\":{\"com.good\":\"bad id\"}}".as_slice(),
                "source_priority_invalid_pack_id",
            ),
        ] {
            std::fs::write(&path, bytes).unwrap();
            let load = load_source_priority(&dir);
            assert!(load.preferred.is_empty());
            assert_eq!(load.warnings, vec![code.to_string()]);
        }
        let big = vec![b' '; MAX_SOURCE_PRIORITY_BYTES + 1];
        std::fs::write(&path, big).unwrap();
        let load = load_source_priority(&dir);
        assert!(load.preferred.is_empty());
        assert_eq!(load.warnings, vec!["source_priority_too_large".to_string()]);
    }

    #[test]
    fn unknown_fields_ignored_and_case_preserved() {
        let dir = temp_dir("unknown");
        let path = source_priority_path(&dir);
        std::fs::write(
            &path,
            br#"{"schema":1,"future":true,"preferred":{"com.Example.Pay":"pack.Exact"}}"#,
        )
        .unwrap();
        let load = load_source_priority(&dir);
        assert!(load.warnings.is_empty());
        assert_eq!(
            load.preferred,
            vec![("com.Example.Pay".to_string(), "pack.Exact".to_string())]
        );
    }

    #[test]
    fn set_validates_key_and_pack_id() {
        let dir = temp_dir("validate");
        assert_eq!(
            set_source_preference(&dir, ".bad", Some("pack.a")).unwrap_err(),
            "invalid_pkg_key"
        );
        assert_eq!(
            set_source_preference(&dir, "com.a", Some("bad id")).unwrap_err(),
            "invalid_pack_id"
        );
    }

    #[test]
    fn cache_hits_on_unchanged_file_and_invalidates_on_write_or_external_change() {
        let dir = temp_dir("cache");
        let path = source_priority_path(&dir);
        clear_source_priority_cache();
        set_source_preference(&dir, "com.cache.one", Some("pack.v1")).unwrap();
        let reads_start = DISK_READ_COUNT.with(std::cell::Cell::get);
        let first = load_source_priority(&dir);
        let reads_after_first = DISK_READ_COUNT.with(std::cell::Cell::get);
        assert_eq!(reads_after_first, reads_start + 1);
        assert_eq!(
            first.preferred,
            vec![("com.cache.one".to_string(), "pack.v1".to_string())]
        );
        // 文件未变化时命中缓存，不再次 read。
        let second = load_source_priority(&dir);
        assert_eq!(
            DISK_READ_COUNT.with(std::cell::Cell::get),
            reads_after_first
        );
        assert_eq!(second, first);
        // 进程内写入后缓存失效（即便 mtime 粒度相同也能立即看到新值）。
        set_source_preference(&dir, "com.cache.one", Some("pack.v2")).unwrap();
        let third = load_source_priority(&dir);
        assert_eq!(
            third.preferred,
            vec![("com.cache.one".to_string(), "pack.v2".to_string())]
        );
        // 外部替换文件且长度变化后自动刷新。
        std::fs::write(
            &path,
            br#"{"schema":1,"preferred":{"com.cache.one":"pack.external.longer"}}"#,
        )
        .unwrap();
        let fourth = load_source_priority(&dir);
        assert_eq!(
            fourth.preferred,
            vec![(
                "com.cache.one".to_string(),
                "pack.external.longer".to_string()
            )]
        );
    }

    #[test]
    fn concurrent_writes_are_serialized_without_temp_leaks() {
        let dir = temp_dir("concurrent");
        let mut handles = Vec::new();
        for i in 0..8 {
            let dir = dir.clone();
            handles.push(std::thread::spawn(move || {
                let pkg = format!("com.concurrent.app{i}");
                let pack = format!("pack.worker{i}");
                set_source_preference(&dir, &pkg, Some(&pack)).unwrap();
            }));
        }
        for handle in handles {
            handle.join().unwrap();
        }
        clear_source_priority_cache();
        let loaded = load_source_priority(&dir);
        assert!(loaded.warnings.is_empty());
        assert_eq!(loaded.preferred.len(), 8);
        for entry in std::fs::read_dir(&dir).unwrap().flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            assert!(!name.ends_with(".tmp"), "leftover tmp file: {name}");
            assert!(!name.ends_with(".bak"), "leftover bak file: {name}");
        }
    }
}
