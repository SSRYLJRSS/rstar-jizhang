//! 用户覆盖文件 `auto_overrides.ini` 解析与缓存（ADR-0082 §4）。
//!
//! 固定内部路径 `filesDir/rules/auto_overrides.ini`；独立于 `auto_rules.ini`。
//! 坏行/坏段逐行隔离，`[meta] schema` 非 1 整体回退默认；warning 只含行号+错误码。

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use rstar_autoparse::catalog::{is_valid_pkg_spec, is_valid_scene_id, RuleMode};
use rstar_autoparse::overrides::{AppOverride, Overrides, SceneOverride};

/// 覆盖文件大小上限（UTF-8 字节）。
pub const MAX_OVERRIDES_BYTES: u64 = 256 * 1024;

/// 覆盖解析/加载状态（供 `RuleCatalogDto.overrides`）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OverridesStatus {
    /// 文件成功加载且 schema 合法。
    pub loaded: bool,
    /// 仅行号+错误码，多项分号连接。
    pub warning: Option<String>,
}

/// 解析结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedOverrides {
    /// 纯数据覆盖。
    pub overrides: Overrides,
    /// 行号+错误码列表。
    pub warnings: Vec<String>,
}

struct OverridesCache {
    path: PathBuf,
    mtime: Option<SystemTime>,
    len: u64,
    overrides: Overrides,
    status: OverridesStatus,
}

static OVERRIDES: Mutex<Option<OverridesCache>> = Mutex::new(None);

/// 内部覆盖文件路径。
pub fn overrides_path(rules_dir: &Path) -> PathBuf {
    rules_dir.join("auto_overrides.ini")
}

fn warn_line(line: usize, code: &str) -> String {
    format!("line {line}: {code}")
}

enum Section {
    None,
    Ignore,
    Meta,
    App(String),
    Scene(String, String),
}

/// 解析覆盖文本（零 IO）。
pub fn parse_overrides_text(text: &str) -> ParsedOverrides {
    let mut overrides = Overrides {
        loaded: true,
        apps: Vec::new(),
        scenes: Vec::new(),
    };
    let mut warnings: Vec<String> = Vec::new();
    let mut schema_seen = false;
    let mut schema_value: Option<i64> = None;
    let mut schema_invalid = false;
    let mut section = Section::None;
    let mut key_seen: Vec<String> = Vec::new();
    let mut seen_sections: Vec<String> = Vec::new();

    for (idx, raw) in text.lines().enumerate() {
        let line_no = idx + 1;
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            let Some(end) = line.find(']') else {
                warnings.push(warn_line(line_no, "unknown_section"));
                section = Section::Ignore;
                continue;
            };
            if !line[end + 1..].trim().is_empty() {
                warnings.push(warn_line(line_no, "unknown_section"));
                section = Section::Ignore;
                continue;
            }
            let header = line[1..end].trim();
            key_seen.clear();
            let (keyword, rest) = match header.split_once(':') {
                Some((k, r)) => (k.trim().to_ascii_lowercase(), Some(r)),
                None => (header.to_ascii_lowercase(), None),
            };
            let parsed = match (keyword.as_str(), rest) {
                ("meta", None) => {
                    if !seen_sections.iter().any(|s| s == "meta") {
                        seen_sections.push("meta".to_string());
                    } else {
                        warnings.push(warn_line(line_no, "duplicate_section"));
                    }
                    schema_seen = false;
                    schema_value = None;
                    schema_invalid = false;
                    Section::Meta
                }
                ("app", Some(pkg)) if is_valid_pkg_spec(pkg) => {
                    let norm = format!("app:{pkg}");
                    if seen_sections.iter().any(|s| s == &norm) {
                        warnings.push(warn_line(line_no, "duplicate_section"));
                        overrides.apps.retain(|a| a.pkg_spec != pkg);
                    } else {
                        seen_sections.push(norm);
                    }
                    if !overrides.apps.iter().any(|a| a.pkg_spec == pkg) {
                        overrides.apps.push(AppOverride {
                            pkg_spec: pkg.to_string(),
                            ignore_version: false,
                        });
                    }
                    Section::App(pkg.to_string())
                }
                ("scene", Some(target)) => match target.split_once(':') {
                    Some((pkg, scene_id))
                        if is_valid_pkg_spec(pkg) && is_valid_scene_id(scene_id) =>
                    {
                        let norm = format!("scene:{pkg}:{scene_id}");
                        if seen_sections.iter().any(|s| s == &norm) {
                            warnings.push(warn_line(line_no, "duplicate_section"));
                            overrides
                                .scenes
                                .retain(|s| !(s.pkg_spec == pkg && s.scene_id == scene_id));
                        } else {
                            seen_sections.push(norm);
                        }
                        if !overrides
                            .scenes
                            .iter()
                            .any(|s| s.pkg_spec == pkg && s.scene_id == scene_id)
                        {
                            overrides.scenes.push(SceneOverride {
                                pkg_spec: pkg.to_string(),
                                scene_id: scene_id.to_string(),
                                enabled: None,
                                modes_off: Vec::new(),
                            });
                        }
                        Section::Scene(pkg.to_string(), scene_id.to_string())
                    }
                    _ => {
                        warnings.push(warn_line(line_no, "unknown_section"));
                        Section::Ignore
                    }
                },
                _ => {
                    warnings.push(warn_line(line_no, "unknown_section"));
                    Section::Ignore
                }
            };
            section = parsed;
            continue;
        }
        let Some((key_raw, value_raw)) = line.split_once('=') else {
            if !matches!(section, Section::Ignore | Section::None) {
                warnings.push(warn_line(line_no, "unknown_key"));
            }
            continue;
        };
        let key = key_raw.trim().to_ascii_lowercase();
        let value = value_raw.trim();
        if key.is_empty() {
            if !matches!(section, Section::Ignore | Section::None) {
                warnings.push(warn_line(line_no, "unknown_key"));
            }
            continue;
        }
        match &section {
            Section::None | Section::Ignore => {}
            Section::Meta => {
                if key != "schema" {
                    warnings.push(warn_line(line_no, "unknown_key"));
                    continue;
                }
                if key_seen.iter().any(|k| k == &key) {
                    warnings.push(warn_line(line_no, "duplicate_key"));
                } else {
                    key_seen.push(key.clone());
                }
                schema_seen = true;
                match value.parse::<i64>() {
                    Ok(1) => schema_value = Some(1),
                    _ => {
                        schema_value = None;
                        schema_invalid = true;
                        warnings.push(warn_line(line_no, "invalid_schema"));
                    }
                }
            }
            Section::App(pkg) => {
                if key != "ignore_version" {
                    warnings.push(warn_line(line_no, "unknown_key"));
                    continue;
                }
                if key_seen.iter().any(|k| k == &key) {
                    warnings.push(warn_line(line_no, "duplicate_key"));
                } else {
                    key_seen.push(key.clone());
                }
                let parsed = match value {
                    "0" => Some(false),
                    "1" => Some(true),
                    _ => None,
                };
                let Some(flag) = parsed else {
                    warnings.push(warn_line(line_no, "invalid_value"));
                    continue;
                };
                if let Some(entry) = overrides.apps.iter_mut().find(|a| &a.pkg_spec == pkg) {
                    entry.ignore_version = flag;
                }
            }
            Section::Scene(pkg, scene_id) => {
                let entry = overrides
                    .scenes
                    .iter_mut()
                    .find(|s| &s.pkg_spec == pkg && &s.scene_id == scene_id);
                match key.as_str() {
                    "enabled" => {
                        if key_seen.iter().any(|k| k == &key) {
                            warnings.push(warn_line(line_no, "duplicate_key"));
                        } else {
                            key_seen.push(key.clone());
                        }
                        let parsed = match value {
                            "0" => Some(false),
                            "1" => Some(true),
                            _ => None,
                        };
                        let Some(flag) = parsed else {
                            warnings.push(warn_line(line_no, "invalid_value"));
                            continue;
                        };
                        if let Some(entry) = entry {
                            entry.enabled = Some(flag);
                        }
                    }
                    "modes_off" => {
                        if key_seen.iter().any(|k| k == &key) {
                            warnings.push(warn_line(line_no, "duplicate_key"));
                        } else {
                            key_seen.push(key.clone());
                        }
                        let modes = parse_modes_off(value);
                        let Some(modes) = modes else {
                            warnings.push(warn_line(line_no, "invalid_value"));
                            continue;
                        };
                        if let Some(entry) = entry {
                            entry.modes_off = modes;
                        }
                    }
                    _ => warnings.push(warn_line(line_no, "unknown_key")),
                }
            }
        }
    }

    let loaded = schema_seen && schema_value == Some(1) && !schema_invalid;
    if !loaded {
        if warnings.is_empty() {
            warnings.push(warn_line(1, "invalid_schema"));
        }
        return ParsedOverrides {
            overrides: Overrides::empty(),
            warnings,
        };
    }
    overrides.loaded = true;
    ParsedOverrides {
        overrides,
        warnings,
    }
}

fn parse_modes_off(value: &str) -> Option<Vec<RuleMode>> {
    let mut out: Vec<RuleMode> = Vec::new();
    if value.trim().is_empty() {
        return Some(out);
    }
    for token in value.split(',') {
        let token = token.trim().to_ascii_lowercase();
        if token.is_empty() {
            continue;
        }
        let mode = RuleMode::parse_str(&token)?;
        if !out.contains(&mode) {
            out.push(mode);
        }
    }
    Some(out)
}

/// 从内存缓存读取；文件缺失/超限/不可读按空覆盖+状态返回。
pub fn load_overrides_with_status(rules_dir: &Path) -> (Overrides, OverridesStatus) {
    let path = overrides_path(rules_dir);
    let meta = std::fs::metadata(&path).ok();
    let mtime = meta.as_ref().and_then(|m| m.modified().ok());
    let len = meta.as_ref().map(|m| m.len()).unwrap_or(0);
    let Ok(mut guard) = OVERRIDES.lock() else {
        return (Overrides::empty(), OverridesStatus::default());
    };
    if let Some(cache) = guard.as_ref() {
        if cache.path == path && cache.mtime == mtime && cache.len == len {
            return (cache.overrides.clone(), cache.status.clone());
        }
    }
    let (overrides, status) = read_overrides_file(&path, meta.as_ref());
    *guard = Some(OverridesCache {
        path,
        mtime,
        len,
        overrides: overrides.clone(),
        status: status.clone(),
    });
    (overrides, status)
}

fn read_overrides_file(
    path: &Path,
    meta: Option<&std::fs::Metadata>,
) -> (Overrides, OverridesStatus) {
    let Some(meta) = meta else {
        return (
            Overrides::empty(),
            OverridesStatus {
                loaded: false,
                warning: None,
            },
        );
    };
    if meta.len() > MAX_OVERRIDES_BYTES {
        return (
            Overrides::empty(),
            OverridesStatus {
                loaded: false,
                warning: Some(warn_line(1, "file_too_large")),
            },
        );
    }
    let bytes = match std::fs::read(path) {
        Ok(b) if b.len() as u64 <= MAX_OVERRIDES_BYTES => b,
        Ok(_) => {
            return (
                Overrides::empty(),
                OverridesStatus {
                    loaded: false,
                    warning: Some(warn_line(1, "file_too_large")),
                },
            )
        }
        Err(_) => {
            return (
                Overrides::empty(),
                OverridesStatus {
                    loaded: false,
                    warning: Some(warn_line(1, "file_unreadable")),
                },
            )
        }
    };
    let text = match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(_) => {
            return (
                Overrides::empty(),
                OverridesStatus {
                    loaded: false,
                    warning: Some(warn_line(1, "invalid_utf8")),
                },
            )
        }
    };
    let parsed = parse_overrides_text(&text);
    let warning = if parsed.warnings.is_empty() {
        None
    } else {
        Some(parsed.warnings.join("; "))
    };
    (
        parsed.overrides.clone(),
        OverridesStatus {
            loaded: parsed.overrides.loaded,
            warning,
        },
    )
}

/// 读取覆盖（JNI/解析层使用）。
pub fn load_overrides(rules_dir: &Path) -> Overrides {
    load_overrides_with_status(rules_dir).0
}

/// 清覆盖缓存（覆盖文件写入后由 `invalidate_rule_caches` 调用）。
pub fn clear_overrides_cache() {
    if let Ok(mut guard) = OVERRIDES.lock() {
        *guard = None;
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;

    #[test]
    fn parses_sections_and_warnings() {
        let text = "\
[meta]
schema = 1

[app:com.tencent.mm]
ignore_version = 1

[scene:com.tencent.mm:wechat.pay_success]
enabled = 0
modes_off = notice, ocr

[scene:com.sankuai.:meituan.bill_detail]
enabled = 1
modes_off = a11y

[apps.legacy]
ignore_version = 1
";
        let parsed = parse_overrides_text(text);
        assert!(parsed.overrides.loaded);
        assert!(parsed.overrides.ignore_version("com.tencent.mm"));
        assert!(!parsed
            .overrides
            .scene_enabled("com.tencent.mm", "wechat.pay_success"));
        assert!(!parsed.overrides.mode_enabled(
            "com.tencent.mm",
            "wechat.pay_success",
            RuleMode::Notice
        ));
        assert!(!parsed.overrides.mode_enabled(
            "com.tencent.mm",
            "wechat.pay_success",
            RuleMode::Ocr
        ));
        assert!(parsed.overrides.mode_enabled(
            "com.tencent.mm",
            "wechat.pay_success",
            RuleMode::A11y
        ));
        assert_eq!(
            parsed.warnings,
            vec!["line 15: unknown_section".to_string()]
        );
    }

    #[test]
    fn duplicate_sections_and_keys_last_wins_with_warnings() {
        let text = "\
[meta]
schema = 1

[app:com.tencent.mm]
ignore_version = 1
ignore_version = 0

[scene:com.tencent.mm:wechat.pay_success]
enabled = 0

[scene:com.tencent.mm:wechat.pay_success]
enabled = 1
";
        let parsed = parse_overrides_text(text);
        assert!(!parsed.overrides.ignore_version("com.tencent.mm"));
        assert!(parsed
            .overrides
            .scene_enabled("com.tencent.mm", "wechat.pay_success"));
        assert!(parsed.warnings.iter().any(|w| w.ends_with("duplicate_key")));
        assert!(parsed
            .warnings
            .iter()
            .any(|w| w.ends_with("duplicate_section")));
    }

    #[test]
    fn bad_lines_isolated_and_schema_mismatch_falls_back() {
        let text = "\
[meta]
schema = 1

[app:com.tencent.mm]
ignore_version = yes

[scene:com.tencent.mm:wechat.pay_success]
enabled = 0
modes_off = a11y, bogus
";
        let parsed = parse_overrides_text(text);
        assert!(parsed.overrides.loaded);
        assert!(!parsed.overrides.ignore_version("com.tencent.mm"));
        assert!(!parsed
            .overrides
            .scene_enabled("com.tencent.mm", "wechat.pay_success"));
        assert_eq!(parsed.warnings.len(), 2);

        let bad_schema = "[meta]\nschema = 2\n[app:com.tencent.mm]\nignore_version = 1\n";
        let parsed = parse_overrides_text(bad_schema);
        assert!(!parsed.overrides.loaded);
        assert!(!parsed.overrides.ignore_version("com.tencent.mm"));
        assert!(parsed.warnings.iter().any(|w| w.contains("invalid_schema")));
    }

    #[test]
    fn orphan_sections_are_silent_and_case_preserved() {
        let text = "\
[meta]
schema = 1

[app:Com.Example.App]
ignore_version = 1

[scene:com.removed.:gone.scene]
enabled = 0
";
        let parsed = parse_overrides_text(text);
        assert!(parsed.warnings.is_empty());
        assert!(parsed.overrides.ignore_version("Com.Example.App"));
        assert!(!parsed.overrides.ignore_version("com.example.app"));
    }
}
