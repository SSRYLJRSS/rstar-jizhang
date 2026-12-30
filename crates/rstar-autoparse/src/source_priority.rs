//! 规则来源优先选择（ADR-0100 覆盖层）。
//!
//! 纯函数、零 IO：校验 `pkg_key` / pack id、按运行时包名查找精确或最长 `.` 前缀
//! 偏好、把首选订阅包移到候选首位，其余保持 `(importedAtMs, pack.id)` 顺序。
//! 首选包不存在/未启用/不覆盖该包名或未命中时自然回退后续候选；场景/方式禁用
//! 由求值层阻断，不切换来源。

use crate::v2compile::V2CompiledPack;

/// `pkg_key` 最大长度。
pub const MAX_PKG_KEY_LEN: usize = 128;

/// `pkg_key` 校验：`[A-Za-z0-9_.-]{1,128}`，禁止以 `.` 开头、含 `..`；大小写原样保留。
pub fn is_valid_pkg_key(key: &str) -> bool {
    if key.is_empty() || key.len() > MAX_PKG_KEY_LEN || key.starts_with('.') {
        return false;
    }
    if key.contains("..") {
        return false;
    }
    key.bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// 订阅 pack id 校验（与冻结 v1 顶层 id 约束一致）。
pub fn is_valid_pack_id(id: &str) -> bool {
    if id.is_empty() || id.len() > 64 {
        return false;
    }
    let mut bytes = id.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// 运行时包名 spec 匹配（精确相等或以 `.` 结尾前缀 `starts_with`，大小写敏感）。
pub fn package_spec_matches_pkg(spec: &str, pkg: &str) -> bool {
    if spec.ends_with('.') {
        pkg.starts_with(spec)
    } else {
        spec == pkg
    }
}

/// 规则包是否声明了覆盖运行时包名的 App 条目。
pub fn pack_covers_package(pack: &V2CompiledPack, pkg: &str) -> bool {
    pack.apps.iter().any(|app| {
        app.package_names
            .iter()
            .any(|spec| package_spec_matches_pkg(spec, pkg))
    })
}

/// 运行时包名查找优先 pack id：先精确 key，再无则最长 `.` 前缀 key。
///
/// 非法 key 在加载阶段已被整体忽略；此处仍跳过非法 key，保证纯函数自洽。
pub fn preferred_pack_for<'a>(preferred: &'a [(String, String)], pkg: &str) -> Option<&'a str> {
    if let Some((_, pack_id)) = preferred
        .iter()
        .find(|(key, _)| is_valid_pkg_key(key) && key == pkg)
    {
        return Some(pack_id.as_str());
    }
    let mut best: Option<(usize, &str)> = None;
    for (key, pack_id) in preferred {
        if !is_valid_pkg_key(key) || !key.ends_with('.') || !pkg.starts_with(key.as_str()) {
            continue;
        }
        let len = key.len();
        if best.is_none_or(|(best_len, _)| len > best_len) {
            best = Some((len, pack_id.as_str()));
        }
    }
    best.map(|(_, pack_id)| pack_id)
}

/// 语义化别名：返回拥有所有权的优先 pack id（便于跨借用边界传入候选）。
pub fn preferred_pack_id(preferred: &[(String, String)], pkg: &str) -> Option<String> {
    preferred_pack_for(preferred, pkg).map(str::to_string)
}

/// 按当前事件包名把有效首选 pack 移到首位；其余保持原顺序。
///
/// 首选 pack 必须在 `packs` 中存在且覆盖该运行时包名；否则回退原始自动顺序。
pub fn ordered_packs<'a>(
    packs: &'a [V2CompiledPack],
    preferred_pack_id: Option<&str>,
    pkg: &str,
) -> Vec<&'a V2CompiledPack> {
    let mut out: Vec<&'a V2CompiledPack> = Vec::with_capacity(packs.len());
    if let Some(id) = preferred_pack_id {
        if let Some(index) = packs
            .iter()
            .position(|pack| pack.id == id && pack_covers_package(pack, pkg))
        {
            out.push(&packs[index]);
            for (i, pack) in packs.iter().enumerate() {
                if i != index {
                    out.push(pack);
                }
            }
            return out;
        }
    }
    out.extend(packs.iter());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pkg_key_validation() {
        assert!(is_valid_pkg_key("com.example.pay"));
        assert!(is_valid_pkg_key("com.Example-App_1."));
        assert!(!is_valid_pkg_key(""));
        assert!(!is_valid_pkg_key(".com.example"));
        assert!(!is_valid_pkg_key("com..example"));
        assert!(!is_valid_pkg_key("com/example"));
        assert!(!is_valid_pkg_key(&"a".repeat(129)));
        assert!(is_valid_pkg_key(&"a".repeat(128)));
    }

    #[test]
    fn exact_then_longest_prefix_case_sensitive() {
        let prefs = vec![
            ("com.example.".to_string(), "pack.short".to_string()),
            ("com.example.pay.".to_string(), "pack.long".to_string()),
            ("com.example.pay".to_string(), "pack.exact".to_string()),
        ];
        assert_eq!(
            preferred_pack_for(&prefs, "com.example.pay"),
            Some("pack.exact")
        );
        assert_eq!(
            preferred_pack_for(&prefs, "com.example.pay.v2"),
            Some("pack.long")
        );
        assert_eq!(
            preferred_pack_for(&prefs, "com.example.other"),
            Some("pack.short")
        );
        assert_eq!(preferred_pack_for(&prefs, "com.Example.pay"), None);
    }
}
