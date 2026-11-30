# WP-04 Android 骨架 + APK 打包流水线（M1 walking skeleton）

## 目标
`cargo run -p xtask -- dist` 产出一个可安装 APK：NativeActivity + eframe 显示「Hello xxjz-rs」，内含一个最小 AccessibilityService 桩。

## 要做的事
1. **先验证 UI 风险（R1）**：引入 `eframe`（最新稳定版；启用 android-native-activity 相关 feature，版本与 feature 名以 docs.rs 为准，写 ADR-0012）+ `xxjz-android` 改为 bin（cdylib 保留）；android_main 里创建最小 egui 界面（一个 Label + 一个 TextField）。装到 api34 模拟器，人工验证：界面渲染、点击 TextField 弹软键盘、**输入中文**。结果（可行/不可行+现象）写 `docs/adr/ADR-0013-ime-result.md`；若不可行：改实验 Slint（ADR-1 备选），并报告切换决策。
2. `java/`：`AndroidManifest.xml`（package=`com.cxincx.xxjzrs`，minSdk 24 / targetSdk 34，application `hasCode=true`，MainActivity=NativeActivity 带meta-data lib 名，`XxjzAccessibilityService` 声明 + `auto_service_config.xml` 迁移 + label）+ `XxjzAccessibilityService.java`（≤120 行：loadLibrary、onAccessibilityEvent 采集文本→nativeOnEvent(String,String,String[])）。
3. `xtask` 流水线 `dist`：cargo ndk 编译（arm64+x86_64，release）→ aapt2 compile/link（android.jar 用 `$SDK/platforms/android-34/android.jar`；assets 目录 `assets-android/`）→ javac + d8 → 打包 .so（未压缩）+ classes.dex → zipalign → apksigner（keystore 复用 `../apk/test.keystore`，密码 android，**输出到 dist/ 不污染仓库根**）。每步失败给出可读错误。工具路径全部从 ANDROID_HOME/NDK_HOME/JAVA_HOME 探测。
4. `install`/`logcat` 子命令：adb install -r；logcat 过滤 `xxjz|AndroidRuntime|FATAL`。
5. 模拟器验收：`xtask dist && xtask install` → 启动出现 Hello 界面；无障碍设置里服务可见可开（开不成功不算失败，WP-09 接线）。

## 验收
APK 在 api34 模拟器安装成功、Hello 界面渲染、IME 验证结论落 ADR；三件套全绿（eframe 依赖加进 workspace 后 host 编译也要过）。
