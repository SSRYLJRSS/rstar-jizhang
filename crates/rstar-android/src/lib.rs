//! rstar-android — 安卓壳 crate。
//!
//! 安卓目标下产出 `librstar_android.so`：
//! - `android_entry`：NativeActivity 入口（android_main → eframe UI）
//! - `jni_bridge`：Java 无障碍桩调用的 JNI 导出 + 平台信息查询（语言/时区/安全区/私有目录）
//!
//! 宿主目标下仅编译纯逻辑模块（`amount`/`timefmt`）与最小桩；开启 `host-preview`
//! feature（ADR-0014）时额外编译完整 egui UI 供 `preview` bin 宿主预览。

/// 纯逻辑：金额键盘输入状态机与金额展示（WP-05 §5）。
pub mod amount;
/// 自动记账服务接线：预检去重状态、草稿→明细映射、短连接入库（WP-09，纯逻辑可单测）。
pub mod auto;
/// 纯逻辑：本地时间字段换算与编辑器（WP-05 记账页）。
pub mod timefmt;

#[cfg(target_os = "android")]
pub mod android_entry;
#[cfg(target_os = "android")]
pub mod jni_bridge;

#[cfg(any(target_os = "android", feature = "host-preview"))]
pub mod ui;

/// 应用名（eframe run_native 标题）。
pub const APP_NAME: &str = "R星记账";
