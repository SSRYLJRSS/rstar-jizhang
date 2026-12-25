//! 来源优先偏好文件 `source_priority.json` 读写（ADR-0100 覆盖层）。
//!
//! 设备本地文件 `<rules_dir>/source_priority.json`，不进入 `auto_overrides.ini`、
//! 不进入订阅 wrapper，也不进入 `.rstar` 备份。格式固定为
//! `{"schema":1,"preferred":{"<pkg_key>":"<pack_id>"}}`，单文件 ≤ 64 KiB；
//! 读取遇到损坏/超限/schema 不符/非法 key 或 pack id 时整体忽略（回落自动顺序）
//! 并返回非阻断 warning；写入使用同目录临时文件 + 原子替换。未知字段读取时忽略，
//! 下次写入不保留（无运行语义）。

use std::path::{Path, PathBuf};

use rstar_autoparse::source_priority::{is_valid_pack_id, is_valid_pkg_key};
use rstar_autoparse::v1json::{self, JsonValue};

/// 来源偏好文件大小上限（UTF-8 字节）。
pub const MAX_SOURCE_PRIORITY_BYTES: usize = 64 * 1024;

/// 文件名。
pub const SOURCE_PRIORITY_FILE: &str = "source_priority.json";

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

/// 读取并校验偏好文件；缺失返回空偏好无 warning。
pub fn load_source_priority(rules_dir: &Path) -> SourcePriorityLoad {
    let path = source_priority_path(rules_dir);
    let bytes = match std::fs::read(&path) {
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

fn replace_file_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|_| "storage_error".to_string())?;
    }
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| "storage_error".to_string())?;
    let tmp = path.with_file_name(format!(".{file_name}.tmp"));
    let bak = path.with_file_name(format!(".{file_name}.bak"));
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

/// 写入规范化偏好（`preferred` 内部排序后原子替换）。
pub fn save_source_priority(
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
    Ok(SourcePriorityLoad {
        preferred,
        warnings: Vec::new(),
    })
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
    let current = load_source_priority(rules_dir);
    // 损坏/非法文件按整体忽略处理；本次写入覆盖为干净规范文件。
    let mut preferred = current.preferred;
    preferred.retain(|(key, _)| key != pkg_key);
    if let Some(pack_id) = pack_id {
        preferred.push((pkg_key.to_string(), pack_id.to_string()));
    }
    save_source_priority(rules_dir, preferred)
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
}
