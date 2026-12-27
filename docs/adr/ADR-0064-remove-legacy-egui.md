# ADR-0064 移除旧 egui 发布线

- 日期：2026-12-09
- 状态：已批准并实施
- 取代：ADR-0012、ADR-0014

## 背景

仓库同时维护两条发布链路：现行 Flutter（`app/`）与旧 egui + NativeActivity 壳。旧线只用于语义对照，Flutter 产物不引用：

- `crates/rstar-android/`：24 个文件、8699 行，只被 `xtask dist` 引用；
- `java/`：NativeActivity 清单与 `XxjzAccessibilityService` 桩，只由 `xtask dist` 编译；
- `assets-android/`：旧 egui 字体与资源（约 8 MB），Flutter 的 `pubspec.yaml` 未引用；
- `xtask dist` / `install`：aapt2 / javac / d8 / zipalign / apksigner 手工管线。

双链路增加维护面，也容易被误当成发布路径。owner 于 2026-12-09 确认移除。

## 决策

1. 删除 `crates/rstar-android/`、`java/`、`assets-android/`，以及根 `Cargo.toml` 的 member 与 `unsafe_code` 例外注释中的对应说明。
2. `crates/xtask` 删除 `dist` / `install` 及其管线助手（aapt2 / javac / d8 / zip / apksigner、NDK/JDK 探测），保留 `import`、`probe-db`、`logcat`。
3. 清理指向已删文件的悬空注释（`rstar-bridge` 的 `api` / `auto` / `auto_jni` / `lib` 与 `Cargo.toml`）。
4. ADR-0012、ADR-0014 标记为被本 ADR 取代；正文保持原样。

## 影响

- 发布只保留 Flutter release APK（`app/`）一条链路；APK 构建与签名仍走现有 App 流程。
- `cargo test --workspace` 用例数 541 → 509，减少的 32 个全部来自删除旧 UI 测试；`scripts/test-floor.txt` 同步下调，未删存活测试。
- `cargo run -p xtask -- help` 只剩 `import`、`probe-db`、`logcat`。
- 宿主端三门与 Flutter 门禁不受影响；`app/android/app/src/main/java/com/cxincx/rstar/RstarAccessibilityService.java` 属 Flutter 原生壳，未动。

## 回滚

- 被删代码仍在 git 历史里：revert 本次提交，或检出本 ADR 落地前的 commit/tag 即可恢复。

## 备选与否决理由

- 保留旧线但停止维护：仍占依赖与 CI 时间，且容易被误当发布路径，否决。
- 先把旧 UI 迁入 Flutter 再删：旧线只用于语义对照，无迁移价值，否决。
