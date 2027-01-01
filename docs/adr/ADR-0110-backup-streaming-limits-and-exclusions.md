# ADR-0110：`.rstar` 备份流式写包、容量上限、配置排除与本地头像入包

- 状态：已批准 / 生效（owner 2027-01-01 拍板备份升级方案，本批实施）
- 相关：[ADR-0040](ADR-0040-rstar-backup-container.md)、[ADR-0050](ADR-0050-rstar-optional-encryption.md)、[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)、[ADR-0091](ADR-0091-network-gate-network-control.md)
- 实施：`crates/rstar-storage/src/{backup_package,backup,photo_sync,restore_bundle}.rs`、`crates/rstar-bridge/src/api_impl/backup.rs`
- 修订注记（2027-01-01，B1b2）：Dart 侧落地写盘前 `storageFreeBytes` 预检
  （备份/上传按 `estimate_rstar_backup().required_free_bytes`；云 `.db` 恢复按
  ledger 加照片估算，查询失败按不足处理）；恢复/导出/另存共享临时文件清理与
  `saved/cancelled/failed` 三态结果；旧 `.db` 缺 meta 一次性回填上传；
  `cloud_include_bundle` 键保留兼容但不再有 UI 入口、不参与上传。排除清单、
  容器格式与 Rust 公共边界不变。
- 修订注记（2027-01-01，B1b2 复核修复）：旧 token 键清理仍通过 `setConfig`
  写空串并读回校验（仓库无删除 API），SQLite 空闲页/WAL 可能暂留历史明文，
  由本 ADR `configs` 排除键保证不进入备份包；不新增物理删除接口。新增
  `alipan_last_token_legacy_marker` 标记键沿用 `alipan_last_*` 前缀排除，
  不新增 Rust 排除清单项、不进入备份包。

## 背景

本地 `.rstar` 写包把当前照片代整目录 `fs::read` 进 `Vec<(String, Vec<u8>)>` 再写 ZIP，
照片多时占用与账本同量级内存且 1000 张/1 GiB 硬截断会让大库备份永久失败；旧写包
把 manifest 放第一个条目，读包与容量上限也沿用同一组紧上限。与此同时 `configs`
清洗只删 `alipan_` 前缀，既清掉用户偏好，又把运行态游标、隐私开关和联网同意带进
备份/恢复；本地 `.rstar` 也缺少成员头像引用口径。本决策固定这些公共边界。

## 决策

### 1. 流式写包与后置 manifest

- `write_package` 的公共输入改为磁盘路径：照片用 `PhotoInput { key, path }`，
  受管规则用 `RuleInput { override_path, subscriptions }`（订阅为 `file_name + path`）；
  不再接受照片/规则整块字节切片，调用方不得先整体读入内存。
- DB、照片、规则条目以固定 64 KiB 缓冲边流式写入 `ZipWriter` 边计算 SHA-256 与字节数；
  数据流缓冲为 O(64 KiB)。`PackageManifest` 仅保留受 `MAX_MANIFEST_BYTES` 约束的
  条目元数据。
- 新包把 manifest 最后写入 ZIP，条目名为 `manifest.json`（v3/v4 仍沿用现有
  `rstar-backup` 文本 manifest 内容，版本与字段不变）；读包按 ZIP 中央目录/条目名
  定位 `manifest.json`，同时接受旧包的 `manifest.txt`，不依赖条目序号，兼容旧包
  manifest 在前。重复或同时出现两个 manifest 名一律拒绝。
- 写包先落同目录临时文件，flush/sync 后以 `create_new` 独占占位再同目录 `rename`
  发布（不依赖硬链接；Android FUSE 外部存储通常不支持 `link(2)`）；目标已存在
  （含并发同名备份）时占位创建失败并明确报错，绝不覆盖已有备份；发布后对父目录
  做 best-effort fsync。

### 2. 写读两侧统一容量上限与防炸弹

- 取消 `MAX_PHOTOS=1000` 与 `MAX_TOTAL_BYTES=1 GiB` 的硬死截断；写包与校验/解包
  两侧同步使用：`MAX_PHOTOS=20_000`、`MAX_PACKAGE_ENTRIES=20_200`、单图 ≤64 MiB、
  DB ≤512 MiB、规则域 ≤16 MiB（覆盖 ≤256 KiB、单订阅 ≤2 MiB、订阅 ≤64）、
  manifest ≤8 MiB。任一超限都明确报错，不静默截断。
- 按域校验解压大小与压缩比：每个条目实际解压字节不得超过 manifest/域上限；
  解压后 >64 KiB 的条目压缩比不得超过 100:1（压缩字节为 0 直接拒绝），防止
  ZIP 炸弹与异常压缩比；条目数超过 `MAX_PACKAGE_ENTRIES` 在读包入口拒绝。
- 写/读前磁盘空间由 Dart 侧 `storageFreeBytes` 预检（预留估算 + 64 MiB）；Rust
  导出 `estimate_rstar_backup()` 返回 `RstarBackupEstimateDto`：包文件保守估算
  `estimated_package_bytes` + 两份 DB 临时副本 `scratch_bytes` + 64 MiB =
  `required_free_bytes`；超限/压缩比异常以稳定错误码报告，不新增系统依赖。

### 3. 本地 `.rstar` 含头像；共享云端照片保持 v1

- 本地 `.rstar` 的照片集合取 `details.img_json` 与 `members.avatar_path`
  （`collect_all_refs`，含软删行）；成员头像只随本地 `.rstar` 备份/恢复。
- 共享云端 `photos/` 与 `rstar-photo-manifest/v1` 保持不变：`scan_photo_refs`
  仍只扫明细 `img_json`，不扩头像、不产生 v2 manifest，旧版 App 可继续解析。

### 4. `configs` 排除清单（写包剔除、恢复保留本机值）

- 同一组共享排除函数供 B1 过渡 v3/v4 包、将来 v5 包与 `.db` 快照副本使用；
  写包时在 SQLite 私有副本上删除：
  - 前缀：`alipan_last_*`、`backup_last_*`、`backup_db_*`、`backup_device_*`、
    `backup_install_*`、`photo_sync_*`、`cloud_last_*`、`fx_last_*`、`holiday_*`、
    `auto_draft_*`、`ocr_draft_*`；
  - 精确凭据/隐私键：`alipan_token_bundle`、`alipan_access_token`、
    `alipan_refresh_token`、`alipan_expires_ms`、`alipan_needs_reauth`、
    `alipan_drive_id`、`alipan_folder_id`、`alipan_client_id`、
    `alipan_client_secret`、`alipan_auth_state`、`alipan_code_verifier`、
    `network_enabled`、`fx_enabled`、`fx_consent_version`、`fx_source_order`、
    `fx_self_host_url`、`holiday_online_enabled`。
- 保留 `alipan_auto`、`alipan_keep`、`alipan_upload_mode`、`cloud_include_bundle`、
  `backup_wifi_only`、`fx_recent_currency_ids` 等偏好键与账本上下文键；未知键
  原样留在账本库，绝不进入将来的设置域。
- 恢复时先捕获本机全部排除键的现值，换库后删除候选/旧包中可能夹带的同名键，
  再写回本机现值（本机原本缺失的键保持缺失）：`network_enabled` 等本机隐私
  意愿不被外来包覆盖；排除函数由单测遍历常量与代表键锁定。

### 5. 文件名与旧格式兼容

- `.db` 快照与 `.rstar` 备份文件名的时间戳 `YYYYMMDD-HHmmss` 一律取调用方传入的
  `now_ms`；同秒撞名自动追 `-1`、`-2`、`-3`…，不覆盖已有文件。
- v1/v2/v3/v4 旧包只读兼容不变；本批新包仍为 v3（加密）/v4（明文）。v5 分域
  容器与设置域白名单属于后续批次，不在本批改动。

## 影响（迁移、兼容、测试）

- `write_package` 签名与输入类型变更；bridge `current_photos` 改传路径/逻辑键，
  不整代读入内存；FRB 生成物与双 ABI `.so`、`scripts/native-artifacts.lock`
  随 Rust 改动刷新。
- 合成回归覆盖：>1000 张往返与上限拒绝（照片数/条目数/单图/DB/压缩比）、
  manifest 后置与旧包 manifest 在前、排除键不入包且恢复不复活、保留键生效、
  本地头像入包且云 `scan_photo_refs`/v1 行为不变、同秒文件名不覆盖。
- 冻结的 `ledger-package-v1` 规范与导出内容不变；云端 `v5/`、Keystore 多槽与
  页面改造由 B1b 承接。

## 备选与否决理由

- 继续把照片整代读入内存：大库 OOM 风险未解，否决。
- 只放宽 `MAX_TOTAL_BYTES` 不设分域/压缩比：无法防 ZIP 炸弹与异常输入，否决。
- 把头像加入共享 `photos/` 并升 v2 manifest：旧版 App 会因未知 manifest 版本
  拒绝配对，本轮头像云端同步延后，否决。
- 沿用整表删除 `alipan_*`：误伤 `alipan_auto/_keep/_upload_mode` 等偏好且漏掉
  运行态/隐私键，否决。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（限额/Excluded/流式写包沿用；Excluded 常量迁入 `config_domain` 并新增 `auto_event:`、`cloud_plain_upload_ack`；扫描范围改为 config API 门禁）。
