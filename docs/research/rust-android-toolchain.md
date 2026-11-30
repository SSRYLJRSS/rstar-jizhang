# 调研报告：Rust 安卓工具链与构建流水线（已实测验证）

> 撰写：2026-11-28 主导 agent。**本报告所有关键结论均在本机实测通过**，来源标注见文末。
> 结论摘要先行；细节与命令可直接照抄。

## 1. 结论摘要（已验证）

| 项 | 选型 | 版本 | 验证状态 |
|---|---|---|---|
| 交叉编译 | cargo-ndk | **4.1.2**（crates.io 最新稳定，2025-08-09 发布） | ✅ 实测产出 .so |
| NDK | **r28.2 (28.2.13676358)** | sdkmanager 安装 | ✅ 实测 |
| Rust targets | aarch64-linux-android + x86_64-linux-android | 1.98.1 std | ✅ |
| 16KB 页对齐 | NDK r28 默认开启 | `p_align=0x4000` | ✅ readelf 实测 |
| UI 框架 | **eframe/egui + android-activity (NativeActivity)**（ADR-1） | 待 WP-04 接入 | ⏳ M1 验证 IME |
| 数据库 | rusqlite bundled（ADR-2） | 0.37+ | ⏳ WP-01 验证 |
| 打包 | 无 Gradle：aapt2 → d8 → zipalign → apksigner（ADR-6），由 xtask 编排 | build-tools 36/37 已装 | ⏳ WP-04 |
| 无障碍 | Java 桩 ≤200 行 + jni crate（ADR-7） | — | ⏳ WP-09 |

## 2. 本机环境事实（实测）

- SDK：`C:\Users\33887\AppData\Local\Android\Sdk`（build-tools 36.0.0/37.0.0、platforms android-34/android-37.0、cmdline-tools\latest、licenses 已接受、**platforms 无 android-35/36**，若 targetSdk 用 34 无需补装）
- NDK：`...\Sdk\ndk\28.2.13676358`，clang wrapper 位于 `toolchains\llvm\prebuilt\windows-x86_64\bin\aarch64-linux-android{21..}-clang(.cmd)`（**Windows 下 .cmd 包装器不能直接当 linker；用 cargo-ndk 会自动处理，实测无障碍**）
- JDK21：`C:\Users\33887\Tools\jdk-21.0.13+9`（sdkmanager/apksigner/d8 需要）
- 模拟器：AVD `api34`（Android 14 / x86_64，dsh 已验证可 root）；真机小米 Android 16 arm64
- 网络：`dl.google.com` ✅（0.2s）、`index.crates.io` / `static.crates.io` ✅、腾讯镜像 ✅、**github.com 直连 ❌**（不可用时改走 crates.io 获取一切）、crates.io 的 **API 域名 403**（下载/索引不受影响，搜索 API 不可用，用 `cargo search` 也走 index）
- 磁盘：F: 剩余 188GB；编译废料上限 25GB 由 `scripts/prune-build-cache.sh` + workspace hook 管理（每次 Bash 调用后节流检查：incremental → registry/src → target/* → registry/cache，从旧到新删）

## 3. 可照抄的环境与命令

环境变量（xtask 会设，手动执行时先 export）：

```bash
export ANDROID_HOME='C:\Users\33887\AppData\Local\Android\Sdk'
export NDK_HOME="$ANDROID_HOME\\ndk\\28.2.13676358"
export JAVA_HOME='C:\Users\33887\Tools\jdk-21.0.13+9'
```

交叉编译（**注意参数顺序：cargo 选项必须在 `build` 之后**，`cargo ndk -p xxx build` 会报 `unexpected argument '-p'`）：

```bash
cargo ndk -t arm64-v8a -t x86_64 build -p xxjz-android --release
# 产物：target/aarch64-linux-android/release/libxxjz_android.so
#       target/x86_64-linux-android/release/libxxjz_android.so
```

NDK 包名（sdkmanager）：`ndk;28.2.13676358`（stable 最新 r30.0.16248370 也可用，但 28 是 LTS 线、生态验证最充分；r29/r30 有正式版后可平移，cargo-ndk 不挑 NDK 版本）。

## 4. 无 Gradle 打包流水线（WP-04 实现清单）

build-tools 37.0.0 已含全部所需 exe（实测 `aapt2`、`d8.bat`、`zipalign`、`apksigner.bat` 均在）：

1. **aapt2 compile**：`aapt2 compile --dir assets-android/res -o build/res.zip`（或逐文件）
2. **aapt2 link**：`aapt2 link -o build/base.apk -I $SDK/platforms/android-34/android.jar --manifest java/AndroidManifest.xml --min-sdk-version 24 --target-sdk-version 34 --java build/gen -A assets-android/assets --auto-add-overlay build/res.zip`
   - `--java` 生成 R.java；`-A` 打进 assets（规则 JSON、字体）
   - `extractNativeLibs=false`（`android:extractNativeLibs="false"` 或 manifest 里 `application` 属性）→ **.so 必须 zipalign 在 APK 内 4 字节对齐存放**（aapt2 link 阶段用 `--no-compress-regex` 或直接把 so 放进 apk 再 zipalign）
3. **javac + d8**：`javac -source 11 -target 11 -classpath android.jar -d build/classes build/gen/... build/java/...` → `d8 --release --min-api 24 --lib android.jar --output build/dex build/classes/**/*.class`
   - d8 产物 `classes.dex` 用 `aapt2 link ... -e`? 实际做法：把 classes.dex 加入 zip：`zip -j build/base.apk build/dex/classes.dex`
4. **放 .so**：`zip build/base.apk lib/arm64-v8a/libxxjz_android.so lib/x86_64/libxxjz_android.so`（存档方式 `zip -X`，**不压缩**，未压缩是 extractNativeLibs=false 的前提）
5. **zipalign -f 4**（或 16384 对齐用 `zipalign -f -P 16 4`? 标准 4 即可，so 已由 r28 ELF 对齐兜底）
6. **apksigner**：`apksigner sign --ks test.keystore --ks-pass pass:android --out dist/xxjz-rs.apk build/base.apk`（复用 dsh 的 `apk/test.keystore`，alias android/android；**不要**与原 App 装在同一台机器上时使用相同包名，包名定为 `com.cxincx.xxjzrs` 避免冲突）

> ⚠️ 未验证项：aapt2 link 对 `--no-compress` 的具体 flag 名（WP-04 实现时以 `aapt2 link --help` 为准）；`zip` 命令在 Git Bash 可用性（可用 `tar`/python 或 xtask 内直接写 zip 格式，推荐 xtask 用 `zip` crate 写，零外部依赖）。

## 5. UI 框架对比（ADR-1 依据）

| 框架 | Android 路线 | 纯 Rust UI | IME/中文 | 对 LLM 写码友好度 | 结论 |
|---|---|---|---|---|---|
| **eframe/egui** | android-activity(NativeActivity) + winit，官方仓库有 android 示例 | ✅ | ⚠️ 软键盘可弹出；CJK 组合输入历史上不完善，**M1 必须实测**（记账金额走自绘键盘，风险面缩小到备注/搜索） | 高：立即模式、单文件 UI、训练语料最多 | **首选** |
| Slint | slint-android（Gradle/Java 胶水或 android-activity） | DSL+Rust | 有 IME 支持（需验证） | 中：.slint DSL 语料较少 | **备选**（IME 失败则切） |
| Makepad | 原生 | ✅ | 未查证 | 低：文档少、范式独特 | 不选 |
| Dioxus mobile | 系统 WebView 渲染 | 逻辑 Rust、UI HTML/CSS | ✅（WebView 自带） | 中：rsx+css 双语言 | 不选（与"UI 也用 Rust"目标偏离） |
| Tauri 2 | WebView + Gradle | 同上 | ✅ | 中：配置面大、必须 Gradle | 不选 |

未查证项（诚实声明）：eframe 最新版 Android 特性的具体版本号、Slint 许可条款细节（GPLv3/royalty-free 边界）、Makepad 现状——WP-04 动工时补查一次。来源见 §8。

## 6. AccessibilityService 结构（ADR-7）

```
java/AndroidManifest.xml        # 声明 MainActivity(NativeActivity) + XxjzAccessibilityService
java/com/cxincx/xxjzrs/XxjzAccessibilityService.java   # ≤200 行桩：
    System.loadLibrary("xxjz_android");
    onAccessibilityEvent(ev) → 收集 ev 包名/类名 + root 节点树文本
      → nativeOnEvent(String pkg, String activity, String[] texts) → boolean handled
crates/xxjz-android/src/jni.rs  # #[no_mangle] Java_com_cxincx_xxjzrs_... → 调 xxjz-autoparse::parse
crates/xxjz-autoparse           # 纯 Rust 规则引擎（可 host 单测）
```

要点：
- 服务与 UI 同进程（默认），`.so` 一次加载两处用（NativeActivity 入口 + JNI 导出），无类加载器问题。
- 文本传递用 `String[]`（JNI `jobjectArray`），一次事件一投递，不持久连接。
- MIUI 需要用户手动授权无障碍 + 自启动（真机验收清单 WP-09）。

## 7. 数据层要点（ADR-2，详细见 app-data-model.md）

- 主存储 `ledger.db`（rusqlite bundled，WAL 模式），schema 在 WP-01 定稿。
- ObjectBox 导入器为 **host-only**（`#[cfg(feature="host-import")]`），用 `heed` 只读打开 `data.mdb`。风险：ObjectBox 的 LMDB 版本/参数与 heed 的兼容性——WP-02 第一件事就是用真实 data.mdb 做只读探测试验（在副本上！不许碰原文件）。
- 备选兜底：若 heed 打不开，则引导用户在原 App 里导出 CSV（调研确认导出功能存在），导入器改吃 CSV。**导入器两条路都要在 WP-02 写清楚。**

## 8. 风险清单（按严重度）

| # | 风险 | 缓解 | 验证时点 |
|---|---|---|---|
| R1 | egui Android 中文 IME 不可用 | 备选 Slint；金额自绘键盘规避主要场景 | **M1** |
| R2 | heed 打不开 ObjectBox data.mdb | CSV 兜底路径 | WP-02 首日 |
| R3 | aapt2/d8 手工打包漏项（签名 v2、对齐） | 对照 dsh 已验证的 apktool 流程；M1 全链路演练 | M1 |
| R4 | MIUI 杀后台/无障碍授权难 | WP-09 真机清单；参考原 App 同类实现 | WP-09 |
| R5 | cargo-ndk/crates.io 在本机的网络波动 | 腾讯镜像可用；GitHub 不可达不影响（全部走 crates.io） | 已缓解 |
| R6 | 并发/配额限制（子代理派发受限） | 一次只派一个；关键调研主导自己做 | 进行中 |

## 9. 参考来源

- [NDK r28 Changelog（16KiB 默认对齐）](https://github.com/android/ndk/wiki/Changelog-r28)（网页在本机不可达，内容经 WebSearch 摘要转述）
- [Android 官方：16 KB page sizes](https://developer.android.com/guide/practices/page-sizes)
- [Android Developers Blog：Transition to 16 KB Page Sizes（2025-07）](https://android-developers.googleblog.com/2025/07/transition-to-16-kb-page-sizes-android-apps-games-android-studio.html)
- cargo-ndk 版本：crates.io 索引实测 `max_stable_version=4.1.2`（2025-08-09）
- eframe Android 现状：[egui 仓库](https://github.com/emilk/egui)（未直接核实，WP-04 补查）；社区示例 [egui-android-framework](https://github.com/toffeantyri/egui-android-framework)
- 本机实测记录：见本文 §2、§3（2026-11-28，主导 agent 会话）
