# ADR-0016：UI 层由 eframe/egui 迁移到 Flutter（flutter_rust_bridge 桥接 Rust 后端）

- 日期：2026-11-28
- 状态：**已采纳**（用户拍板），M7 里程碑执行中
- 背景：M0~M6 全部完成后，用户审阅模拟器截图认为 egui 界面过于粗糙，指定 FlClash（Flutter + Material 3）的观感为目标，经三方案对比（Flutter / Slint Material 3 / egui 美化）后选择方案 A。

## 决策

1. **前端**：Flutter（Material 3/Material You），全部 11 个页面以 Dart 重写。
2. **后端**：Rust 零重写。`xxjz-core` / `xxjz-storage` / `xxjz-autoparse` / csvio / importer 经
   [flutter_rust_bridge](https://github.com/fzyzcjy/flutter_rust_bridge)（FRB）生成 Dart 绑定，
   Rust 以 cdylib 随 APK 打包（cargo-ndk 双 ABI）。
3. **无障碍服务**：Java 桩（≤150 行红线不变）+ Manifest 注册保留；JNI `nativeOnEvent` 导出
   迁入 FRB 同一个 cdylib（jni 0.21 代码不动），服务线程照旧短连接 ledger.db。
4. **数据**：`ledger.db` 路径与 schema 不变；WP-02 导入器、csvio、回收站等能力经 FRB 暴露。
5. **工具链**：Flutter SDK 用户目录安装（免管理员）；安卓构建走 Flutter 自带 Gradle wrapper
   （自动下载发行版到 %USERPROFILE%\.gradle）——**ADR-6「无 Gradle」就此被取代**。
6. **egui 旧 UI**：保留在工作区（xxjz-android 的 ui/ 模块与 host-preview bin）直至 Flutter 版
   验收完成后再评估删除；期间 xxjz-android 不再进 Flutter 构建产物（新旧流水线并行）。

## 被取代的决策

- **ADR-1**（eframe/egui + android-activity）→ UI 层替换为 Flutter；ADR-1 当年引入的 IME 验证
  风险由 Flutter 系统 IME 根治（中文组合输入为 Flutter 一等公民）。
- **ADR-6**（无 Gradle 打包流水线）→ aapt2/javac/d8/zipalign/apksigner 手工流水线退役
  （xtask 的 dist/install 保留给旧 egui 构建；新流水线 `flutter build apk`）。
- **ADR-3**（Slint 备选）→ 落空不采用（用户选定 Flutter）；记录在案。

## 理由

- 视觉：Material 3/Material You 与 FlClash 同级，是用户明确的目标观感。
- 后端资产保全：约 1.5 万行 Rust 业务/存储/解析代码全部复用，重写仅限 UI 层。
- IME：Flutter 文本输入走系统 IME，CJK 组合输入从「遗留手测项」变成框架保障。
- 生态：FRB 成熟（rusqlite 常配）、FlClash 同栈先例可参考。

## 代价与风险

- Flutter+Gradle 工具链占盘 ~3-5GB（用户目录，25GB 上限口径继续监控 cargo，Gradle 缓存单列监控）。
- Dart 侧为全新代码域：i18n 文案表需在 Dart 侧消费（Rust i18n 表经 FRB 导出或 Dart 侧 arb 双轨，执行时定）。
- FRB 版本与 Dart/Flutter 版本耦合：锁版本，升级须过四门。

## 执行里程碑（M7）

| WP | 内容 |
|---|---|
| WP-11 | Flutter 工具链 + 工程脚手架 + FRB 最小闭环（首页显示真实 ledger.db 数据的 APK） |
| WP-12 | 主界面组：首页汇总 / 记一笔 / 明细列表（Dart） |
| WP-13 | 管理页组：账户 / 分类 / 账本 / 图表 |
| WP-14 | 功能页组：回收站 / 预算 / 周期 / 报销 + 无障碍服务接入 Flutter 工程 |
| WP-15 | 打磨与验收（对照原 App 截图走查 + 真机手测清单更新） |
