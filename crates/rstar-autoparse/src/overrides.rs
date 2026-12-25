//! 用户覆盖纯数据（ADR-0082 / ADR-0084）：`auto_overrides.ini` 的解析在 bridge 层，
//! 本模块只做零 IO 的查表与生效判定。
//!
//! 键有三套：`[app:<pkg_spec>]`、`[scene:<pkg_spec>:<scene_id>]` 与
//! `[version:<app_key>]`。前两者按运行时包名原样查询（先精确包名段，再无则最长
//! 前缀段；不做大小写折叠、不经过 canonical app key）；`version_groups` 由
//! `version_group_scoped(app_key)` 按 `sub:<pack_id>:<app_index>` **精确匹配**
//! 查表，不参与包名前缀回退，空值/无记录表示自动选择。

use crate::catalog::{RuleMode, SCENES};

/// 应用级覆盖条目。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppOverride {
    /// 精确包名或前缀 spec（原样大小写）。
    pub pkg_spec: String,
    /// 是否忽略版本限制。
    pub ignore_version: bool,
}

/// 场景级覆盖条目。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SceneOverride {
    /// 精确包名或前缀 spec（原样大小写）。
    pub pkg_spec: String,
    /// 场景稳定 id。
    pub scene_id: String,
    /// 场景开关；`None` = 未指定（默认开）。
    pub enabled: Option<bool>,
    /// 显式关闭的方式列表。
    pub modes_off: Vec<RuleMode>,
}

/// 手动版本组选择条目（`[version:<app_key>]`，精确 appKey）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VersionGroupOverride {
    /// `sub:<pack_id>:<app_index>` 形式的 app key。
    pub app_key: String,
    /// 64 位小写 hex 组 id。
    pub group_id: String,
}

/// 用户覆盖数据（纯数据）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Overrides {
    /// 覆盖文件是否成功加载（schema 合法）；false 时等同默认全开。
    pub loaded: bool,
    /// 应用级条目（同一 pkg_spec 至多一条）。
    pub apps: Vec<AppOverride>,
    /// 场景级条目（同一 (pkg_spec, scene_id) 至多一条）。
    pub scenes: Vec<SceneOverride>,
    /// 版本组手动选择（同一 app_key 至多一条，最后写入覆盖）。
    pub version_groups: Vec<VersionGroupOverride>,
}

impl Overrides {
    /// 空覆盖（默认全开、忽略版本关闭）。
    pub fn empty() -> Self {
        Self::default()
    }

    fn find_app(&self, pkg: &str) -> Option<&AppOverride> {
        find_spec(&self.apps, pkg, |entry| entry.pkg_spec.as_str())
    }

    fn find_scene(&self, pkg: &str, scene_id: &str) -> Option<&SceneOverride> {
        self.scenes
            .iter()
            .filter(|entry| entry.scene_id == scene_id)
            .collect::<Vec<_>>()
            .into_iter()
            .find(|entry| entry.pkg_spec == pkg)
            .or_else(|| {
                let mut best: Option<(usize, &SceneOverride)> = None;
                for entry in &self.scenes {
                    if entry.scene_id != scene_id {
                        continue;
                    }
                    if entry.pkg_spec.ends_with('.') && pkg.starts_with(entry.pkg_spec.as_str()) {
                        let len = entry.pkg_spec.len();
                        if best.is_none_or(|(best_len, _)| len > best_len) {
                            best = Some((len, entry));
                        }
                    }
                }
                best.map(|(_, entry)| entry)
            })
    }

    /// 精确 app_key 的手动版本组选择（不做 `.` 后缀匹配）。
    pub fn version_group_scoped(&self, app_key: &str) -> Option<&str> {
        self.version_groups
            .iter()
            .find(|entry| entry.app_key == app_key)
            .map(|entry| entry.group_id.as_str())
    }

    /// 运行时包是否忽略版本限制。
    pub fn ignore_version(&self, pkg: &str) -> bool {
        self.find_app(pkg).is_some_and(|entry| entry.ignore_version)
    }

    /// 场景是否启用（默认 true）。
    pub fn scene_enabled(&self, pkg: &str, scene_id: &str) -> bool {
        self.find_scene(pkg, scene_id)
            .and_then(|entry| entry.enabled)
            .unwrap_or(true)
    }

    /// 某方式是否允许（默认 true；仅当未被 `modes_off` 关闭）。
    pub fn mode_enabled(&self, pkg: &str, scene_id: &str, mode: RuleMode) -> bool {
        !self
            .find_scene(pkg, scene_id)
            .is_some_and(|entry| entry.modes_off.contains(&mode))
    }

    /// 该场景声明的全部内置方式是否至少有一个生效（仅用于内置目录判断）。
    pub fn builtin_scene_effective_modes(&self, pkg: &str, scene_id: &str) -> Vec<RuleMode> {
        SCENES
            .iter()
            .find(|scene| scene.id == scene_id)
            .map(|scene| {
                scene
                    .modes
                    .iter()
                    .copied()
                    .filter(|mode| self.mode_enabled(pkg, scene_id, *mode))
                    .collect()
            })
            .unwrap_or_default()
    }
}

fn find_spec<'a, T>(entries: &'a [T], pkg: &str, spec: impl Fn(&'a T) -> &'a str) -> Option<&'a T> {
    // 先精确包名段。
    if let Some(entry) = entries.iter().find(|entry| spec(entry) == pkg) {
        return Some(entry);
    }
    // 再无则覆盖它的最长前缀段（前缀 spec 以 `.` 结尾）。
    let mut best: Option<(usize, &'a T)> = None;
    for entry in entries {
        let candidate = spec(entry);
        if candidate.ends_with('.') && pkg.starts_with(candidate) {
            let len = candidate.len();
            if best.is_none_or(|(best_len, _)| len > best_len) {
                best = Some((len, entry));
            }
        }
    }
    best.map(|(_, entry)| entry)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_then_longest_prefix_lookup() {
        let o = Overrides {
            loaded: true,
            apps: vec![
                AppOverride {
                    pkg_spec: "com.sankuai.".to_string(),
                    ignore_version: true,
                },
                AppOverride {
                    pkg_spec: "com.sankuai.meituan".to_string(),
                    ignore_version: false,
                },
            ],
            version_groups: vec![],
            scenes: vec![
                SceneOverride {
                    pkg_spec: "com.sankuai.".to_string(),
                    scene_id: "meituan.bill_detail".to_string(),
                    enabled: Some(false),
                    modes_off: vec![RuleMode::A11y],
                },
                SceneOverride {
                    pkg_spec: "com.sankuai.meituan".to_string(),
                    scene_id: "meituan.bill_detail".to_string(),
                    enabled: Some(true),
                    modes_off: vec![RuleMode::Notice],
                },
            ],
        };
        assert!(o.ignore_version("com.sankuai.meituan.takeoutnew"));
        assert!(!o.ignore_version("com.sankuai.meituan"));
        assert!(!o.scene_enabled("com.sankuai.meituan.takeoutnew", "meituan.bill_detail"));
        assert!(o.scene_enabled("com.sankuai.meituan", "meituan.bill_detail"));
        assert!(!o.mode_enabled(
            "com.sankuai.meituan.takeoutnew",
            "meituan.bill_detail",
            RuleMode::A11y
        ));
        assert!(!o.mode_enabled(
            "com.sankuai.meituan",
            "meituan.bill_detail",
            RuleMode::Notice
        ));
        assert!(o.mode_enabled("com.sankuai.meituan", "meituan.bill_detail", RuleMode::A11y));
        assert!(o.mode_enabled("unrelated", "x", RuleMode::Ocr));
    }

    #[test]
    fn dot_terminated_prefix_overrides_match_package_boundary() {
        let o = Overrides {
            loaded: true,
            apps: vec![AppOverride {
                pkg_spec: "com.ss.android.ugc.".to_string(),
                ignore_version: true,
            }],
            scenes: vec![SceneOverride {
                pkg_spec: "com.ss.android.ugc.".to_string(),
                scene_id: "douyin.bill_detail".to_string(),
                enabled: Some(false),
                modes_off: vec![RuleMode::A11y],
            }],
            version_groups: vec![],
        };
        assert!(o.ignore_version("com.ss.android.ugc.aweme"));
        assert!(o.ignore_version("com.ss.android.ugc.aweme.lite"));
        assert!(!o.ignore_version("com.ss.android.ugc"));
        assert!(!o.ignore_version("com.ss.android.ugcx"));
        assert!(!o.scene_enabled("com.ss.android.ugc.aweme", "douyin.bill_detail"));
        assert!(!o.mode_enabled(
            "com.ss.android.ugc.aweme",
            "douyin.bill_detail",
            RuleMode::A11y
        ));
        assert!(o.scene_enabled("com.ss.android.ugc", "douyin.bill_detail"));
        assert!(o.scene_enabled("com.ss.android.ugc.aweme", "other.scene"));
    }

    #[test]
    fn exact_package_case_is_preserved() {
        let o = Overrides {
            loaded: true,
            apps: vec![AppOverride {
                pkg_spec: "com.eg.android.AlipayGphone".to_string(),
                ignore_version: true,
            }],
            scenes: vec![],
            version_groups: vec![],
        };
        assert!(o.ignore_version("com.eg.android.AlipayGphone"));
        assert!(!o.ignore_version("com.eg.android.alipaygphone"));
    }
}
