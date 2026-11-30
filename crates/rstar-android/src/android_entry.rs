//! NativeActivity 入口：android_main → eframe。
//! 见 docs/adr/ADR-0012-eframe-android.md、ADR-0013-ime-result.md。

// no_mangle/extern 导出是 unsafe 边界（AGENTS.md §3 允许的例外，ADR-0012）
#![allow(unsafe_code)]

use android_activity::AndroidApp;
use rusqlite::Connection;

use crate::ui::{env::UiEnv, font, RstarApp};

/// 安卓入口。`android.app.lib_name = "rstar_android"` 由 NativeActivity 调起。
#[unsafe(no_mangle)]
pub fn android_main(app: AndroidApp) {
    // MVP 骨架不装 logger（log 宏无 logger 时为 no-op，不影响运行）
    let env = UiEnv::android(&app);
    let font_bytes = read_packaged_font(&app);
    let conn = open_storage(&app);
    // UI 每帧经此句柄刷新系统栏 insets（启动时窗口未挂载，一次性取样恒为 0）
    let app_for_ui = app.clone();

    let options = eframe::NativeOptions {
        android_app: Some(app),
        ..Default::default()
    };
    if let Err(e) = eframe::run_native(
        crate::APP_NAME,
        options,
        Box::new(move |cc| {
            font::install(&cc.egui_ctx, font_bytes);
            crate::ui::apply_base_style(&cc.egui_ctx);
            let mut app_ui = RstarApp::new(conn, env);
            app_ui.set_android_app(app_for_ui);
            Ok(Box::new(app_ui))
        }),
    ) {
        log::error!("eframe run_native 失败: {e}");
    }
}

/// 读取 APK 内打包的 OFL 中文字体（失败返回 None，走 font.rs 系统字体兜底）。
fn read_packaged_font(app: &AndroidApp) -> Option<Vec<u8>> {
    use std::ffi::CString;
    let name = CString::new(font::PACKAGED_FONT_ASSET).ok()?;
    let mut asset = app.asset_manager().open(&name)?;
    asset.buffer().ok().map(|b| b.to_vec())
}

/// 打开应用私有目录下的 `ledger.db`（首次运行建账种子在 RstarApp::new 内写入）。
/// 打开失败降级为内存库（仅本次会话有效，数据不落盘），保证 App 不崩溃。
fn open_storage(app: &AndroidApp) -> Connection {
    let file_db = crate::jni_bridge::files_dir(app).and_then(|dir| {
        rstar_storage::open(&dir.join("ledger.db"))
            .map_err(|e| log::error!("文件库打开失败，降级内存库: {e}"))
            .ok()
    });
    let conn = file_db.or_else(|| {
        rstar_storage::open_memory()
            .map_err(|e| log::error!("内存库打开失败: {e}"))
            .ok()
    });
    match conn {
        Some(c) => c,
        // 不变量：bundled SQLite 打开内存库失败仅在进程 OOM 等不可恢复场景出现，
        // 无可用的兜底连接，此时直接终止（AGENTS §3 构造不变量例外，需注释说明）。
        None => {
            log::error!("SQLite 完全不可用，终止进程");
            std::process::abort();
        }
    }
}
