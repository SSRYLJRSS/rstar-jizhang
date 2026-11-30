//! 中文字体安装（ADR-0013 正式方案落地，WP-05 前置项）。
//!
//! 优先级：
//! 1. 入口显式提供的字节（安卓 = APK 打包资产 `fonts/NotoSansSC-Regular.otf`，OFL 许可）；
//! 2. 安卓系统字体兜底（`/system/fonts`，不参与分发）；
//! 3. 宿主预览兜底：仓库内 `assets-android/assets/fonts/`（仅本地开发读取）。
//!
//! 可分发字体只有 OFL/可商用许可（见 `assets-android/assets/fonts/LICENSE-OFL.txt`）。

use eframe::egui;

/// APK 内打包字体路径（相对 `assets-android/assets/`，xtask 以 `-A` 打进 APK assets）。
pub const PACKAGED_FONT_ASSET: &str = "fonts/NotoSansSC-Regular.otf";

/// 注册进 egui 的字体名。
const FONT_NAME: &str = "noto-sc";

/// 安卓系统字体兜底（ADR-0013 实测 NotoSansCJK-Regular.ttc 命中）。
#[cfg(target_os = "android")]
const SYSTEM_FALLBACKS: [&str; 3] = [
    "/system/fonts/NotoSansCJK-Regular.ttc",
    "/system/fonts/NotoSansSC-Regular.otf",
    "/system/fonts/DroidSansFallback.ttf",
];

/// 把一段字体字节挂到 Proportional 族。成功返回 true。
fn add_cjk(fonts: &mut egui::FontDefinitions, bytes: Vec<u8>) -> bool {
    fonts.font_data.insert(
        FONT_NAME.to_string(),
        std::sync::Arc::new(egui::FontData::from_owned(bytes)),
    );
    match fonts.families.get_mut(&egui::FontFamily::Proportional) {
        Some(proportional) => {
            proportional.push(FONT_NAME.to_string());
            true
        }
        None => false,
    }
}

/// 安装中文字体。`primary` 为入口读到的打包字体字节（可空）。
pub fn install(ctx: &egui::Context, primary: Option<Vec<u8>>) {
    let mut fonts = egui::FontDefinitions::default();
    let mut installed = false;
    if let Some(bytes) = primary {
        installed = add_cjk(&mut fonts, bytes);
    }
    #[cfg(target_os = "android")]
    if !installed {
        for path in SYSTEM_FALLBACKS {
            if let Ok(bytes) = std::fs::read(path) {
                installed = add_cjk(&mut fonts, bytes);
                break;
            }
        }
    }
    #[cfg(not(target_os = "android"))]
    if !installed {
        if let Some(path) = repo_font_path() {
            if let Ok(bytes) = std::fs::read(&path) {
                installed = add_cjk(&mut fonts, bytes);
            }
        }
    }
    if installed {
        ctx.set_fonts(fonts);
        log::info!("CJK 字体已安装");
    } else {
        log::warn!("未找到可用 CJK 字体，中文可能显示为方块");
    }
}

/// 宿主预览兜底：仓库内打包字体（compile-time 相对路径，仅宿主读取）。
#[cfg(not(target_os = "android"))]
fn repo_font_path() -> Option<std::path::PathBuf> {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../assets-android/assets/fonts/NotoSansSC-Regular.otf");
    if path.is_file() {
        Some(path)
    } else {
        None
    }
}
