//! UI 运行环境参数（语言 / 本地时区偏移 / 安全区像素 / 系统夜间模式）。
//!
//! 由平台入口构造，App 内只读（安全区与夜间模式每帧刷新）：
//! - 安卓：JNI 查询（[`crate::jni_bridge`]，失败均有兜底值）；
//! - 宿主预览：环境变量（ADR-0014）。

use eframe::egui;
use rstar_core::i18n::Lang;

/// 主题偏好（WP-10a）：默认跟随系统深浅色，用户可在账本页手动覆盖。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ThemePref {
    /// 跟随系统夜间模式（默认）。
    #[default]
    FollowSystem,
    /// 强制浅色。
    Light,
    /// 强制深色。
    Dark,
}

impl ThemePref {
    /// 该偏好下是否用深色主题（`system_dark` = 系统当前是否夜间）。
    pub fn is_dark(self, system_dark: bool) -> bool {
        match self {
            Self::FollowSystem => system_dark,
            Self::Light => false,
            Self::Dark => true,
        }
    }
}

/// UI 运行环境。
#[derive(Debug, Clone)]
pub struct UiEnv {
    /// 界面语言（跟随系统 locale）。
    pub lang: Lang,
    /// 本地时区相对 UTC 偏移（毫秒，东区为正）。
    pub utc_offset_ms: i64,
    /// 顶部安全区（状态栏/刘海，物理像素）。
    pub inset_top_px: i32,
    /// 底部安全区（导航条，物理像素）。
    pub inset_bottom_px: i32,
    /// 系统是否处于夜间（深色）模式（WP-10a 主题）。
    pub dark: bool,
}

#[cfg(target_os = "android")]
impl UiEnv {
    /// 安卓：JNI 探测系统语言/时区/安全区/夜间模式；任一查询失败取默认值。
    pub fn android(app: &android_activity::AndroidApp) -> Self {
        let (top, bottom) = crate::jni_bridge::system_bar_insets_px(app).unwrap_or((0, 0));
        Self {
            lang: crate::jni_bridge::system_lang(app).unwrap_or_default(),
            utc_offset_ms: crate::jni_bridge::utc_offset_ms(app).unwrap_or(0),
            inset_top_px: top.max(0),
            inset_bottom_px: bottom.max(0),
            dark: crate::jni_bridge::system_night_mode(app).unwrap_or(false),
        }
    }
}

#[cfg(not(target_os = "android"))]
impl UiEnv {
    /// 宿主预览：
    /// - `RSTAR_LANG`（zh/en，缺省回落到 `LANG`，再缺省中文）；
    /// - `RSTAR_TZ_OFFSET_MIN`（本地时区偏移分钟数，东区为正，缺省 0 = UTC）；
    /// - `RSTAR_DARK`（"1"/"true" = 夜间模式预览，缺省浅色）。
    ///
    /// 宿主端 std 无法直接取系统时区/主题，预览工具由开发者显式指定即可。
    pub fn host() -> Self {
        let lang = match std::env::var("RSTAR_LANG") {
            Ok(v) => Lang::from_tag(&v),
            Err(_) => std::env::var("LANG")
                .map(|v| Lang::from_tag(&v))
                .unwrap_or_default(),
        };
        let offset_min: i64 = std::env::var("RSTAR_TZ_OFFSET_MIN")
            .ok()
            .and_then(|v| v.trim().parse().ok())
            .unwrap_or(0);
        let dark = matches!(
            std::env::var("RSTAR_DARK").ok().as_deref().map(str::trim),
            Some("1") | Some("true")
        );
        Self {
            lang,
            utc_offset_ms: offset_min * 60_000,
            inset_top_px: 0,
            inset_bottom_px: 0,
            dark,
        }
    }
}

impl UiEnv {
    /// 安全区换算成 egui 边距（物理像素 ÷ pixels_per_point，夹紧到 0..=64pt）。
    #[allow(clippy::float_arithmetic)] // 渲染坐标换算，与金额无关（ADR-8 只约束存储）
    pub fn inset_margin(&self, ctx: &egui::Context) -> egui::Margin {
        let ppp = ctx.pixels_per_point();
        let to_pt = |px: i32| -> i8 { ((px as f32 / ppp).round() as i32).clamp(0, 64) as i8 };
        egui::Margin {
            left: 0,
            right: 0,
            top: to_pt(self.inset_top_px),
            bottom: to_pt(self.inset_bottom_px),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn theme_pref_resolves_dark() {
        // 跟随系统：随系统夜间态；Light/Dark 为强制覆盖
        assert!(!ThemePref::default().is_dark(false));
        assert!(ThemePref::default().is_dark(true));
        assert!(!ThemePref::Light.is_dark(true));
        assert!(ThemePref::Dark.is_dark(false));
    }

    #[test]
    fn host_env_dark_flag() {
        // RSTAR_DARK=1/true → 夜间预览；其它值/缺省 → 浅色
        // 注：环境变量跨测试共享，此处仅验证解析逻辑分支（不设变量时缺省浅色）
        if std::env::var("RSTAR_DARK").is_err() {
            assert!(!UiEnv::host().dark);
        }
    }
}
