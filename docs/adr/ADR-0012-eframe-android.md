# ADR-0012 eframe 0.37 Android 集成与 JNI 选型

- 日期：2026-11-28
- 状态：被 ADR-0064 取代（代码已删除）

## 决策
1. UI 框架 `eframe = "0.37"`，features：`glow` + `default_fonts` + `android-native-activity`。
   - 依据（crates.io 索引 + 源码核实）：`NativeOptions.android_app: Option<winit::platform::android::activity::AndroidApp>`（epi.rs:433）；
     `run_native(app_name: &str, NativeOptions, AppCreator) -> Result`（lib.rs:288）；
     `Renderer::Glow` 为默认（epi.rs:637）。default feature 集为空，必须显式开 glow。
2. `android-activity = "0.6"`（winit 0.30.13 依赖同版本，native-activity 后端）。
3. JNI 用 `jni = "0.21"`：0.22 重构了 Env/Reference API 且语料少；0.21 稳定、训练语料丰富。
4. zip 打包用 `zip = "7"`（`SimpleFileOptions` + `raw_copy_file`，.so 一律 STORED）。
5. `xxjz-android` 的 eframe 依赖全部 `cfg(target_os = "android")` 门控：宿主端 crate 为薄桩，
   保证 workspace 三件套在 Windows 上零开销通过。

## 验证记录
- cargo ndk -t arm64-v8a -t x86_64 build -p xxjz-android --release 产出 .so（见 GOALS.md 进度看板）。
- 注意：cargo ndk 的 cargo 选项必须放在 `build` 之后（`cargo ndk -t ... build -p xxjz-android`）。
