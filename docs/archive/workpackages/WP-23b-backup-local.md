# WP-23b 本地备份/恢复 + 账单导入导出（P1，设备端）

## 前置

- WP-23a 的平台通道（`pickFile` / `saveFileAs`）。
- `xxjz-storage/src/csvio.rs` 已有 CSV 导出/导入（WP-10a），PC 侧可用，设备端无入口。
- 规格：`docs/ui-spec/07-spec-settings-admin.md` §8；原版备份页 `backup_activity.xml`。

## 交付

### 1. 备份文件格式（ADR-0019）

- 位置：应用外置目录 `<external-files>/小星记账备份/`（`getExternalStorageDirectory()`，无需权限）；
  可由用户在文件管理器/电脑上看到并拷走。
- 文件：`xxjz-YYYYMMDD-HHmmss.db`（SQLite 一致性快照，`VACUUM INTO`）+ 同名 `.json` 清单
  （`schema_version`、`created_ms`、`detail_count`、`amount_sum_cents`、`app_version`）。
- 恢复：校验清单与库结构（`schema_version` ≤ 当前、必需表存在）→ 先把当前库复制为
  `xxjz-before-restore-<ts>.db`（安全副本）→ 覆盖 `ledger.db` → 重开连接 → 返回新 `AppInfo`。

### 2. 后端（`crates/xxjz-storage/src/backup.rs` 新增 + bridge）

> 导入口径：转账必须有「账户2」；借贷（借入/借出）允许为空，与库内 `target_account_id` 可空一致。

```rust
pub struct BackupFileDto {
    pub path: String,
    pub name: String,
    pub size_bytes: i64,
    pub created_ms: i64,
    pub detail_count: i64,
    pub amount_sum_cents: i64,
    pub schema_version: i64,
    pub valid: bool,
}
pub fn backup_dir() -> Result<String, BridgeError>;      // 建目录并返回
pub fn create_backup() -> Result<BackupFileDto, BridgeError>;
pub fn list_backups() -> Result<Vec<BackupFileDto>, BridgeError>;   // 新→旧
pub fn restore_backup(path: String) -> Result<AppInfo, BridgeError>;
pub fn delete_backup(path: String) -> Result<(), BridgeError>;

pub fn export_csv(book_id: i64, start_ms: i64, end_ms: i64) -> Result<String, BridgeError>; // 返回临时文件路径
pub fn import_csv(path: String) -> Result<ImportReportDto, BridgeError>; // { inserted, skipped }
```

- `VACUUM INTO` 用当前会话连接（`CONN`）；**先输出到库所在目录（应用内部存储）的临时文件，再 `fs::copy` 到备份目录**——
  Android 外置存储由 FUSE 挂载，SQLite 直接写目标文件可能因锁/临时文件语义失败；
  恢复时先 `*CONN = None` 释放文件锁再替换。
- 备份/恢复/导入导出都不得触碰用户原始库以外的文件；`path` 只接受备份目录内路径（防目录穿越，
  规范化后必须 `starts_with(backup_dir)`）。

### 3. 前端

`app/lib/src/pages/backup_page.dart`（`/backup`）：

1. 本地备份卡：目录路径（长按复制）、「立即备份」、上次备份时间；
2. 备份列表：名称 + 时间 + 大小 + 明细笔数；行操作「恢复」（两击确认）/「另存为」（SAF）/「删除」；
3. 自动备份卡：开关（`auto_backup`）、频率（每天/每 3 天/每周）、保留份数（3/5/10）、
   上次成功时间（`backup_last_ms`）；开关状态联动外壳 ☁ 红点（读同一键）；
4. 触发时机：`AppShell` 启动 + `AppLifecycleState.resumed` 时检查是否到期（间隔 + 上次时间），
   到期则静默备份（失败不弹窗，仅在页面显示上次错误）。

`app/lib/src/pages/import_export_page.dart`（`/import-export`）：

1. 导出 CSV：范围（本月/今年/全部）→ `export_csv` → `saveFileAs`；成功提示条数；
2. 导入 CSV：`pickFile` → `import_csv` → 报告（成功 N 笔 / 跳过 M 行）+ 提示「导入来源=导入」；
3. 微信/支付宝账单导入：本包**不做**，页面明示「暂不支持，请先用 CSV」（见 WP-24）。

### 4. l10n

新增备份/导入导出相关中英 key；页面禁硬编码中文。

## 验收

1. 三门全绿；FRB + `.so` + analyze 0。
2. 装机：造 3 笔 → 立即备份 → 文件出现在备份目录、清单明细数=3；
   改一笔金额 → 恢复 → 数字回到 3 笔态（DB 与首页汇总同时核对）；
   恢复前自动生成 `before-restore` 副本。
3. 导出 CSV → SAF 保存到下载目录 → 用文本编辑器核对表头 14 列；
   删除一行表头外的坏行 → 导入 → 报告跳过 1 行、明细数正确。
4. 目录穿越：`restore_backup("../ledger.db")` 必须报错（单测）。

## 红线

- 恢复必须先做安全副本；不得删除用户备份目录内其它文件。
- 不引入 zip/压缩依赖（单文件 db + json 足够；体积由 SQLite 自身页管理）。
