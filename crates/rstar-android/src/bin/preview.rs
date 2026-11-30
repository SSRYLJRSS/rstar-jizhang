//! 宿主 UI 预览（ADR-0014）：不装 APK 就调 UI，数据写内存库。
//!
//! 运行：`cargo run -p rstar-android --features host-preview --bin preview`
//! 可选环境变量：`RSTAR_LANG`（zh/en）、`RSTAR_TZ_OFFSET_MIN`（时区偏移分钟数，东区为正）。

#[cfg(not(target_os = "android"))]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    use rstar_android::ui::{env::UiEnv, font, RstarApp};

    let env = UiEnv::host();
    // 预览一律内存库 + 建账种子：不落盘、不碰真实数据（AGENTS §1.3）
    let conn = rstar_storage::open_memory()?;
    rstar_storage::seed::seed_default_data(&conn)?;

    let options = eframe::NativeOptions::default();
    eframe::run_native(
        rstar_android::APP_NAME,
        options,
        Box::new(move |cc| {
            // primary=None：font.rs 自动回落到仓库内打包 OFL 字体
            font::install(&cc.egui_ctx, None);
            rstar_android::ui::apply_base_style(&cc.egui_ctx);
            Ok(Box::new(RstarApp::new(conn, env)))
        }),
    )?;
    Ok(())
}

#[cfg(target_os = "android")]
fn main() {
    // 安卓目标不构建本 bin（required-features 门控），此分支仅保底
}
