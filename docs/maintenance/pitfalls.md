# 维护手册：环境、构建、装机排错

> 本文件是 `AGENTS.md` 的**按需展开**，不常驻上下文。只有动手构建/装机/排障时才读对应小节。
> 最后校准：2026-11-30（Rstar / R星记账）。

## 1. 环境

| 变量 | 值 |
|---|---|
| `ANDROID_HOME` | `C:\Users\33887\AppData\Local\Android\Sdk` |
| `NDK_HOME` | `<SDK>\ndk\28.2.13676358` |
| `JAVA_HOME` | `C:\Users\33887\Tools\jdk-21.0.13+9` |
| Flutter | `/f/tools/flutter/bin`（3.50.x） |
| 国内镜像 | `PUB_HOSTED_URL=https://pub.flutter-io.cn`、`FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` |

`xtask` 会自动探测 SDK/JDK；Flutter 命令需自己带 PATH 与镜像变量。

## 2. 构建与发布

```bash
cd /f/vibecode/jizhang/rust-rewrite

# Rust 检查（宿主侧）
cargo fmt --all
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace                 # 基线 279 tests

# Flutter 检查
cd app && flutter analyze && flutter test

# 发布 APK（唯一发布路径）
cd /f/vibecode/jizhang/rust-rewrite/app
flutter build apk --release
# 产物：app/build/app/outputs/flutter-apk/app-release.apk
```

`cargo run -p xtask -- dist` 是**旧 egui 版**的流水线（产物 `dist/rstar-rs.apk`），
与 Flutter 发布无关，不要拿它当发布依据。

## 3. 改过 `crates/rstar-bridge/**` 之后（最高频事故）

Rust 侧改动必须同时刷新三样东西，否则 APK 里是旧符号，启动即崩：

```bash
# ① 重新生成 Dart 绑定（版本严格 2.13.0）
flutter_rust_bridge_codegen generate

# ② 重编双 ABI .so
cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release

# ③ 覆盖到 Flutter 的 jniLibs
cp target/aarch64-linux-android/release/librstar_bridge.so \
   app/android/app/src/main/jniLibs/arm64-v8a/
cp target/x86_64-linux-android/release/librstar_bridge.so \
   app/android/app/src/main/jniLibs/x86_64/
```

校验（两条都要过）：

```bash
# 16KB 页对齐：LOAD 段 Align 必须是 0x4000
"$NDK_HOME/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-readelf.exe" -l \
  app/android/app/src/main/jniLibs/arm64-v8a/librstar_bridge.so | grep LOAD

# JNI 符号名必须是 Java_com_cxincx_rstar_*
"$NDK_HOME/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-nm.exe" -D \
  app/android/app/src/main/jniLibs/arm64-v8a/librstar_bridge.so | grep Java_com_cxincx
```

## 4. 装机验收（adb）

- **包名**：`com.cxincx.rstar_flutter`（applicationId 与 namespace 同名）。
  启动：`adb shell monkey -p com.cxincx.rstar_flutter -c android.intent.category.LAUNCHER 1`。
  `am start -n <pkg>/.MainActivity` 会报 Activity 不存在，不要用。
- **首帧**：release 在模拟器约 10s。先轮询 `dumpsys window | grep mCurrentFocus` 命中包名，
  再 `sleep 6~8` 截图；否则截到闪屏。
- **点击坐标**：不要目测截图缩放后的坐标。先 `adb shell wm size` 取真实像素（1080×2340 @440dpi → 2.75 px/dp），
  或直接 `uiautomator dump` 拿 bounds 中心点。脚本：`scripts/ui_probe.py`。
  键盘类规则网格：内边距 16dp、键宽 `(屏宽 − 2×16dp − 3×4dp)/4`、行高 56dp。
- **深色模式**：`adb shell cmd uimode night yes|no`，然后 force-stop 重启才生效。
- **查库（硬证据）**：`adb root` 后
  `adb shell sqlite3 -header -column /data/data/com.cxincx.rstar_flutter/files/ledger.db "<SQL>"`。
  金额看 `amount_cents`（分）、时间看 `time_ms`、软删看 `deleted`。界面数字与库内数字要同时核。

## 5. 常见故障速查

| 现象 | 先查 |
|---|---|
| 启动闪屏后桌面 / 卡 logo | jniLibs 没刷或 FRB 版本不一致（§3）；`adb logcat | grep -i flutt` |
| 数字与操作对不上 | 先怀疑口径：软删过滤、账单月起算日、转账/借贷是否计入。查 `month_summary`/`recalc_balance`/页面聚合是否同一 SQL |
| 无障碍服务被杀（ANR） | 服务只应遍历 `AUTO_APPS` 白名单包；自家包/输入法/systemui 必须直接忽略（ADR-0021）。看 `/data/anr` |
| 备份/恢复报锁 | `VACUUM INTO` 先写库目录临时文件再 `fs::copy`；恢复前必须释放全局连接（ADR-0019） |
| 阿里云盘 403/参数错 | `getDriveInfo` 用 POST；`check_name_mode` 只认 ignore/auto_rename/refuse/check_name_and_hash；OSS 预签名 PUT 不能带 Content-Type（ADR-0023） |
| 表单被输入法盖住 | 含 TextField 的 Sheet 必须 `ConstrainedBox(maxHeight: 屏高×0.9)` + `SingleChildScrollView`；参照 `accounts_page.dart` |
| 行内控件被推出屏幕 | 禁止在 `Row` 里嵌 `right_to_left`（egui 时代踩过，Flutter 语义也不同） |

## 6. 编译缓存

- `target/` 与 `app/build/` **不要手动删**。
- `scripts/prune-build-cache.sh`（hook 每 10 次 Bash 调用节流执行）把 cargo 缓存压在 25GiB 以内。
- 预览：`bash scripts/prune-build-cache.sh --dry-run`。
