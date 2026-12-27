# ADR-0022：品牌改名 R星记账 / Rstar（与旧版数据兼容）

- 状态：接受（2026-11-30）
- 相关：ADR-0016 / ADR-0019 / WP-23b / WP-23c

## 背景

重写版此前沿用「小星记账」名称（应用名 `小星记账RS`、包名 `com.cxincx.xxjz_flutter`、
`xxjz-*` crate）。用户要求与原版「小星记账」明确区分：显示名统一为 **R星记账**，
英文名 **Rstar**；新产生的数据与旧品牌隔离；同时必须能继续恢复原版的历史数据。

## 决策

1. **用户可见名**：中文 `R星记账`（含无障碍服务说明、授权等待文案、CSV 默认文件名），
   英文 `Rstar`（`l10n.dart` 与 `values-en/strings.xml`）。
2. **Android 标识**：`applicationId`/`namespace` = `com.cxincx.rstar_flutter`；
   无障碍服务类 `com.cxincx.rstar.RstarAccessibilityService`，JNI 符号同步为
   `Java_com_cxincx_rstar_RstarAccessibilityService_*`；原生库 `librstar_bridge.so`
   （`System.loadLibrary("rstar_bridge")`，FRB stem 同名）。
3. **Rust/Dart 命名**：workspace crate 改为 `rstar-core / rstar-storage /
   rstar-autoparse / rstar-bridge / rstar-android`（模块名 `rstar_*`）；Flutter 包名
   `rstar_flutter`；MethodChannel 为 `com.cxincx.rstar_flutter/platform`。
4. **新数据与旧品牌隔离**：
   - 本地备份目录 `R星记账备份`，新文件名前缀 `rstar-*.db`，恢复前安全副本
     `rstar-before-restore-*`；
   - 云端目录 `R星记账备份`（新上传只写这里）；
   - CSV 默认文件名 `R星记账-*.csv`。
5. **历史数据兼容（只读兼容，不迁移库格式）**：
   - 备份列表同时识别旧前缀 `xxjz-*.db`，并排除旧安全副本 `xxjz-before-restore-*`；
   - 备份页额外扫描旧目录 `小星记账备份`，其快照可恢复/另存/删除；
   - 云盘列表在旧目录 `小星记账备份` 存在时只读并入（按 file_id 去重）；
   - 数据库 schema、`.db` 文件格式、CSV 列格式均未改变：原版导出的 CSV 与旧 `.db`
     备份可直接导入/恢复；
   - 自动记账「自家通知」识别同时接受 `R星记账`、`Rstar`、`小星记账`，避免旧通知被二次解析。
6. **旧安装数据不做自动迁移**：`applicationId` 变更后系统视为新应用（新数据目录）。
   旧 build 的账本通过「备份文件导入/恢复」或 CSV 导入迁移；旧 build 可继续安装共存。

## 影响

- 升级用户需重新开启无障碍服务（服务组件名变化），旧服务条目失效。
- JNI 符号、Kotlin/Java 包路径、`.so` 名、FRB codegen 必须成对更新，否则启动即崩；
  已按 AGENTS.md『生成物与注释』重建双 ABI `librstar_bridge.so` 并校验 `p_align=0x4000`。
- `xtask dist` 仍构建旧 egui 壳（`xxjz-android` → 现 `rstar-android`），Flutter APK
  仍走 `flutter build apk`，构建口径不变。
- 文档/ADR 的历史记录保留原文，仅当前约束与命令更新为新名称。
