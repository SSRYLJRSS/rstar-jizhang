//! 用户覆盖文件 `auto_overrides.ini` 解析与缓存（ADR-0082 §4）。
//!
//! 固定内部路径 `filesDir/rules/auto_overrides.ini`；独立于 `auto_rules.ini`。
//! 坏行/坏段逐行隔离，`[meta] schema` 非 1 整体回退默认；warning 只含行号+错误码。

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use rstar_autoparse::catalog::{is_valid_pkg_spec, is_valid_scene_id, RuleMode};
use rstar_autoparse::overrides::{AppOverride, Overrides, SceneOverride, VersionGroupOverride};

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
    Version(String),
}

fn is_valid_version_app_key(key: &str) -> bool {
    !key.is_empty()
        && key.len() <= 128
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

fn is_valid_group_id(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// 解析覆盖文本（零 IO）。
pub fn parse_overrides_text(text: &str) -> ParsedOverrides {
    let mut overrides = Overrides {
        loaded: true,
        apps: Vec::new(),
        scenes: Vec::new(),
        version_groups: Vec::new(),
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
                ("version", Some(app_key)) if is_valid_version_app_key(app_key) => {
                    let norm = format!("version:{app_key}");
                    if seen_sections.iter().any(|s| s == &norm) {
                        warnings.push(warn_line(line_no, "duplicate_section"));
                        overrides.version_groups.retain(|v| v.app_key != app_key);
                    } else {
                        seen_sections.push(norm);
                    }
                    Section::Version(app_key.to_string())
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
            Section::Version(app_key) => {
                if key != "version_group" {
                    warnings.push(warn_line(line_no, "unknown_key"));
                    continue;
                }
                if key_seen.iter().any(|k| k == &key) {
                    warnings.push(warn_line(line_no, "duplicate_key"));
                } else {
                    key_seen.push(key.clone());
                }
                if value == "auto" || value.is_empty() {
                    overrides.version_groups.retain(|v| &v.app_key != app_key);
                    continue;
                }
                if !is_valid_group_id(value) {
                    warnings.push(warn_line(line_no, "invalid_value"));
                    continue;
                }
                if let Some(entry) = overrides
                    .version_groups
                    .iter_mut()
                    .find(|v| &v.app_key == app_key)
                {
                    entry.group_id = value.to_string();
                } else {
                    overrides.version_groups.push(VersionGroupOverride {
                        app_key: app_key.clone(),
                        group_id: value.to_string(),
                    });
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
    fn blank_version_group_clears_selection_like_auto() {
        let id = "a".repeat(64);
        let text =
            format!("[meta]\nschema = 1\n[version:sub:example.pack:0]\nversion_group = {id}\n");
        let parsed = parse_overrides_text(&text);
        assert_eq!(
            parsed.overrides.version_group_scoped("sub:example.pack:0"),
            Some(id.as_str())
        );
        assert!(parsed.warnings.is_empty());

        let cleared = format!("{text}version_group =   \n");
        let parsed = parse_overrides_text(&cleared);
        assert_eq!(
            parsed.overrides.version_group_scoped("sub:example.pack:0"),
            None
        );
        assert_eq!(parsed.warnings, vec!["line 5: duplicate_key".to_string()]);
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

#[cfg(test)]
mod override_vector_tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use rstar_autoparse::v1json::{self, JsonValue};

    const OVERRIDE_VECTORS: &str =
        include_str!("../../../docs/rules/test-vectors/override-cases.json");

    fn req_str<'a>(value: &'a JsonValue, key: &str) -> &'a str {
        value
            .get(key)
            .and_then(JsonValue::as_str)
            .unwrap_or_else(|| panic!("missing/non-string {key}"))
    }

    fn req_bool(value: &JsonValue, key: &str) -> bool {
        value
            .get(key)
            .and_then(JsonValue::as_bool)
            .unwrap_or_else(|| panic!("missing/non-bool {key}"))
    }

    fn opt_bool(value: Option<&JsonValue>) -> Option<bool> {
        match value {
            None | Some(JsonValue::Null) => None,
            Some(JsonValue::Bool(b)) => Some(*b),
            other => panic!("expected bool|null, got {other:?}"),
        }
    }

    fn is_kebab_id(id: &str) -> bool {
        if id.is_empty() || id.starts_with('-') || id.ends_with('-') || id.contains("--") {
            return false;
        }
        id.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    }

    fn string_vec(value: &JsonValue, key: &str) -> Vec<String> {
        value
            .get(key)
            .and_then(JsonValue::as_array)
            .unwrap_or_else(|| panic!("missing array {key}"))
            .iter()
            .map(|item| item.as_str().expect("array item string").to_string())
            .collect()
    }

    #[test]
    fn override_vectors_parse_cases_match_parser() {
        let root = v1json::parse(OVERRIDE_VECTORS).expect("strict parse override vectors");
        assert_eq!(
            root.get("vectorSchema")
                .and_then(JsonValue::as_i64)
                .expect("vectorSchema"),
            1
        );
        assert_eq!(
            root.get("suite")
                .and_then(JsonValue::as_str)
                .expect("suite"),
            "override"
        );
        assert_eq!(
            root.get("spec").and_then(JsonValue::as_str).expect("spec"),
            "rule-pack-v1"
        );
        let cases = root
            .get("cases")
            .and_then(JsonValue::as_array)
            .expect("cases array");
        assert!(cases.len() >= 15, "override vectors must have >= 15 cases");
        let mut seen: Vec<String> = Vec::new();
        for (idx, case) in cases.iter().enumerate() {
            let id = case
                .get("id")
                .and_then(JsonValue::as_str)
                .unwrap_or_else(|| panic!("case {idx} id"));
            assert!(is_kebab_id(id), "case id not kebab-case: {id}");
            assert!(!seen.iter().any(|x| x == id), "duplicate id {id}");
            seen.push(id.to_string());
        }
        let required = [
            "parse-ignore-version",
            "parse-version-group-scoped",
            "parse-duplicate-section",
            "parse-invalid-value",
            "parse-mixed-ignore-keys",
            "parse-orphan-scene",
            "parse-unknown-section-on-version",
            "write-preserve-version-on-ignore-toggle",
            "write-preserve-version-on-scene-toggle",
            "write-clear-version-auto",
            "write-set-version-group",
            "write-preserve-other-app-version-section",
            "write-preserve-orphans-and-comments",
            "write-omit-auto",
            "write-preserve-stale-id",
        ];
        for id in required {
            assert!(seen.iter().any(|x| x == id), "missing required id {id}");
        }
        let mut parse_count = 0usize;
        let mut write_count = 0usize;
        for (idx, case) in cases.iter().enumerate() {
            let id = case
                .get("id")
                .and_then(JsonValue::as_str)
                .unwrap_or_else(|| panic!("case {idx} id"));
            let kind = req_str(case, "kind");
            match kind {
                "parse" => {
                    parse_count += 1;
                    let parsed = parse_overrides_text(req_str(case, "input"));
                    let expect = case.get("expect").expect("expect object");
                    assert_eq!(
                        parsed.overrides.loaded,
                        req_bool(expect, "loaded"),
                        "{id}: loaded"
                    );
                    assert_eq!(
                        parsed.warnings,
                        string_vec(expect, "warnings"),
                        "{id}: warnings"
                    );
                    let expected_apps: Vec<(String, bool)> = expect
                        .get("apps")
                        .and_then(JsonValue::as_array)
                        .expect("expect.apps")
                        .iter()
                        .map(|item| {
                            (
                                req_str(item, "pkgSpec").to_string(),
                                req_bool(item, "ignoreVersion"),
                            )
                        })
                        .collect();
                    let actual_apps: Vec<(String, bool)> = parsed
                        .overrides
                        .apps
                        .iter()
                        .map(|entry| (entry.pkg_spec.clone(), entry.ignore_version))
                        .collect();
                    assert_eq!(actual_apps, expected_apps, "{id}: apps");
                    let expected_scenes: Vec<(String, String, Option<bool>, Vec<String>)> = expect
                        .get("scenes")
                        .and_then(JsonValue::as_array)
                        .expect("expect.scenes")
                        .iter()
                        .map(|item| {
                            (
                                req_str(item, "pkgSpec").to_string(),
                                req_str(item, "sceneId").to_string(),
                                opt_bool(item.get("enabled")),
                                string_vec(item, "modesOff"),
                            )
                        })
                        .collect();
                    let actual_scenes: Vec<(String, String, Option<bool>, Vec<String>)> = parsed
                        .overrides
                        .scenes
                        .iter()
                        .map(|entry| {
                            (
                                entry.pkg_spec.clone(),
                                entry.scene_id.clone(),
                                entry.enabled,
                                entry
                                    .modes_off
                                    .iter()
                                    .map(|mode| mode.as_str().to_string())
                                    .collect(),
                            )
                        })
                        .collect();
                    assert_eq!(actual_scenes, expected_scenes, "{id}: scenes");
                    let expected_groups: Vec<(String, String)> = expect
                        .get("versionGroups")
                        .and_then(JsonValue::as_array)
                        .expect("expect.versionGroups")
                        .iter()
                        .map(|item| {
                            (
                                req_str(item, "appKey").to_string(),
                                req_str(item, "groupId").to_string(),
                            )
                        })
                        .collect();
                    let actual_groups: Vec<(String, String)> = parsed
                        .overrides
                        .version_groups
                        .iter()
                        .map(|entry| (entry.app_key.clone(), entry.group_id.clone()))
                        .collect();
                    assert_eq!(actual_groups, expected_groups, "{id}: versionGroups");
                }
                "write" => {
                    write_count += 1;
                    assert!(case.get("args").is_some(), "{id}: write case requires args");
                    assert!(
                        case.get("expect").is_some(),
                        "{id}: write case requires expect"
                    );
                }
                other => panic!("{id}: unknown kind {other}"),
            }
        }
        assert!(parse_count >= 7, "parse cases must cover parser semantics");
        assert!(write_count >= 8, "write cases must cover writer semantics");
    }
}
