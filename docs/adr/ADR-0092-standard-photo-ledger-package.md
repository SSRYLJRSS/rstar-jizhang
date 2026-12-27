# ADR-0092：带图片标准账单包（photo-package-v1）导入导出契约

- 状态：**已批准 / 生效（owner 2026-12-21 拍板 Q79-1 B、Q79-3a A、Q79-3b B、Q79-4 A；79-A 公共 bridge API/DTO 评审通过，79-B1/B2/E/C/D 按本 ADR 实施）**
- 日期：2026-12-21
- 决策编号：item 79（带账单图片的标准导入导出包 `photo-package-v1`；Q79-1 B 导入 + 导出可再导入图文包）
- 关联：[ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)（18 列标准单表与导出范围）、[ADR-0027](ADR-0027-local-calendar-windows.md)（本地日历与 UTC 毫秒）、[ADR-0077](ADR-0077-multi-currency-ledger.md)（历史外币快照）、[ADR-0081](ADR-0081-schema-v12-cleanup-member-loan-only.md)（成员仅借贷对方）、[ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)（错误前缀注册表）、[ADR-0068](ADR-0068-cloud-photo-incremental-backup.md)（照片代与云同步保持有效）。
- 唯一文件规范：[`docs/import/photo-package-v1.md`](../import/photo-package-v1.md)（Skill 副本 `references/photo-package-v1.md` 逐字节一致，SHA-256 见 `.sha256`）。
- 范围：本 ADR 冻结 `photo-package-v1` **导入 + 导出**公共文件格式、导出范围/跳过/限额、全部导入/导出 Bridge DTO 与 API 签名、会话状态机、写门/锁顺序、补图/撤销与审计 schema、错误码与 l10n 冻结文案、公共 bridge API/DTO 评审结论。**79-A 只落文档、转换 Skill 与门禁，不改 Rust/bridge/App 生产代码**。
- 后续注记：[ADR-0107](ADR-0107-unified-ledger-package.md) 新增统一标准账单包 `ledger-package-v1`；本 ADR 冻结的 `photo-package-v1/v2` 作为历史兼容分支保持原严格校验与 `PHOTO_PKG_ERR:`；`export_photos_zip` 按 ADR-0107 §5 在 B2 原子清理，其余旧 `photo_import_*`/`photo_export_*`/`account_init_*` 与 `photo_export_package` 保留。

## 背景

1. 现有 `standard-ledger-v1` 只承载 18 列业务流水，照片附件（`img_json`）不随表格往返；用户需要一种可导入、也可从账本导出并再次导入的“账单 + 图片”标准包，而不是只能看不能导回的旧照片 ZIP（`book_<id>/... + manifest.csv`）。
2. owner 已于 2026-12-21 拍板：
   - **Q79-1 B**：同时实现导入（挂图到明细、支持补图与撤销）与导出（可再导入图文包）；Q79-1 C（OCR 从图建账）未选。
   - **Q79-3a A**：导出全账本业务流水与对应图片；排除软删/回收站、系统对账行、退款子单/差额行；不按日期/批次筛选。
   - **Q79-3b B**：缺图/不可打包/图片记录损坏三类跳过并列明，不静默、不伪造、不拒绝整包；单张 >8 MiB 只跳过；空账本不产包。
   - **Q79-4 A**：支持“先导入标准账单，再用同字节账单的图文包补图”，可撤销可审计；`allowDuplicate` 不是补图；映射默认 3 列手工/本地模型模板。

## 决策

### 1. `photo-package-v1` 文件格式（导入 + 导出）

完整字段与值域见 [`docs/import/photo-package-v1.md`](../import/photo-package-v1.md)。冻结要点：

1. **顶层白名单**：ZIP 根只允许 `ledger.csv` **或** `ledger.xlsx`（恰好一个）、`photos.csv`（必填）、`photos/`（零图时可缺省；存在且为空同义）与可选的 `export-manifest.json`（导出包固定必含）。不允许其他顶层文件/目录。
2. **ledger**：导入接受严格 18 列 `standard-ledger-v1` CSV 或 XLSX（工作表优先「账单」，否则首表；旧六表拒绝）；**导出固定 `ledger.csv`**（18 列、UTF-8 BOM + CRLF，与标准 CSV 导出同序列化），不产出 `ledger.xlsx`。账单至少 1 条数据行；0 行不产包。
3. **`photos.csv` 固定 4 列**：`数据行号,图片顺序,图片路径,SHA256`。
   - `数据行号`= 标准账单数据行序号（跳过表头与完全空行后从 1 起，CSV/XLSX 语义一致，不是物理行号），范围 `1..数据行数`。
   - `图片顺序`= 同一行内展示顺序，导入时从 1 连续 `1..K`；**导出按实际随包图片每行从 1 连续重编 `1..M`**（跳过缺图/不可打包/损坏后不断号）；同一 `(数据行号, 图片顺序)` 不得重复。
   - `图片路径`= 以 `photos/` 开头的相对 ZIP 根路径；禁止绝对路径、反斜杠、`..`/`.` 段、空段、控制字符；长度 ≤200 字符、层级 ≤6；必须存在且不得被重复引用；`photos/` 下不得有孤儿文件。
   - `SHA256`= 图片原始字节的 64 位小写十六进制 SHA-256。
   - 原 `img_json` 顺序只记在 `export-manifest.json` 的可空 `source_order`，绝不写进 `photos.csv`。
4. **格式**：仅 JPEG/JPG、PNG、WebP，扩展名与魔数双校验；GIF（含动图）与 HEIC/HEIF 拒绝（`unsupported_photo_format`）。不引入第三方解码依赖。
5. **限额**：单张 ≤8 MiB；总数 ≤2,000；ZIP ≤64 MiB；`photos/**` 解压总量 ≤128 MiB；ZIP 条目 ≤2,500；`ledger` 沿用标准规范（CSV ≤64 MiB/≤50,000 行；XLSX 单 XML ≤16 MiB、累计 XML ≤48 MiB、文件 ≤64 MiB、条目 ≤256）；拒绝加密 ZIP、符号链接、重复/大小写冲突路径、声明与实测不符、路径穿越。
6. **压缩比仅约束 `photos/**`**：解压后 >64 KiB 要求 `uncompressed / compressed ≤ 100`，`compressed == 0 && uncompressed > 0` 拒绝；`ledger.xlsx` 的 XML 与文本条目不受 100:1 限制，仍受各自大小/条目/累计限额。
7. **零图语义**：`photos.csv` 仅表头时 `photos/` 目录条目可缺省；存在且为空与缺省等价接受；不得含任何未引用文件。
8. **空账本 0 行**：不导出、不产空包。App `photo_export_probe` 返回 `ledger_rows=0` 且其余计数 0（不写盘）；`photo_export_begin` 直调返回 `PHOTO_EXPORT_ERR:no_ledger_rows`，不创建 `.part`、不 spawn；Skill 导出/制作脚本报「没有可转换的账目」、退出非 0、不产出/不保留 ZIP；离线校验器对仅表头/0 行包返回 `PHOTO_PKG_ERR:no_ledger_rows`。

### 2. `export-manifest.json` 冻结结构与上限

导出包固定必含，导入包可选接受；任何存在的 manifest 都受下列约束，**导入与导出两侧统一强制**（不满足返回/报错 `PHOTO_PKG_ERR:invalid_export_manifest`，Skill 校验器同码并退出非 0）：

- UTF-8 **严格 JSON**（拒绝重复键、`NaN`/`Infinity`、非法转义、尾随垃圾），最终 JSON 字节数 ≤1 MiB（1,048,576 字节）。
- 固定字段（不得缺/多）：

```json
{
  "format": "photo-package-v1",
  "kind": "export",
  "exported_at_ms": 1766300000000,
  "ledger_file": "ledger.csv",
  "ledger_rows": 1,
  "photos_included": 1,
  "photo_bytes": 67,
  "missing_count": 0,
  "unsupported_count": 0,
  "missing_photos": [],
  "unsupported_photos": [],
  "invalid_refs": []
}
```

- 每个跳过项固定 7 字段：`data_row`、`source_order`、`source_index`、`detail_id`、`source_batch_id`、`key`、`reason`：
  - `data_row`：`1..ledger_rows` 的导出数据行号。
  - `source_order`：`Option<i64>`，原 `img_json` 数组引用位置（1 起）；仅审计说明，`photos.csv` 不使用；整行语法损坏为 `null`。
  - `source_index`：`Option<i64>`，非法/损坏引用可确定原数组下标时 0 起；整行语法损坏为 `null`。
  - `detail_id` / `source_batch_id`：`Option<i64>`（App 侧本机数据库标识，`source_batch_id=0` 表示无批次；Skill 侧无 DB 标识时均为 `null`）。
  - `key`：只在引用是合法相对键时写原相对键（如 `book_1/x.jpg`）；损坏/非法引用一律写空串 `""`，绝不写原始 `img_json` 内容、绝对路径、设备路径或控制字符。
  - `reason`：固定枚举 `missing_file`（仅 `missing_photos`）、`unsupported_format` / `photo_too_large` / `read_error`（仅 `unsupported_photos`）、`invalid_img_json`（`invalid_refs`；单个非法元素也可带 `read_error` / `unsupported_format`）。
- `missing_count = len(missing_photos)`；`unsupported_count = len(unsupported_photos)`；`invalid_refs` 条数以数组长度为准（不另设字段）。
- `photo_bytes` = 最终写入 ZIP 的全部图片条目原始字节总和，**含同一内容在多行/多顺序的重复条目，非去重唯一字节**。
- **整行 `img_json` 语法损坏固定产出一条 `invalid_refs`**：`key=""`、`source_order=null`、`source_index=null`、`reason="invalid_img_json"`，不写原值；该行不再产生其他跳过项。单个非法数组元素写入 `invalid_refs`（可确定的 `source_order`/`source_index` 保留，`key=""`、固定 reason）。
- **跳过项硬上限**：`missing_photos + unsupported_photos + invalid_refs` 合计 ≤5,000 条；与 manifest ≤1 MiB 一起，在 probe/begin 与 Skill 导出侧以同一最终严格 JSON 序列化函数、同一 `exported_at_ms` 预算；超限统一 `PHOTO_EXPORT_ERR:export_limit_exceeded`，不写半成品、不放宽、不截断。
- manifest 仅作说明/审计统计，**导入与 `photos.csv` 不以 manifest 数组决定映射或缺图**。

### 3. 导出范围、缺图/不可打包/损坏与空间预算

1. **导出范围（写死）**：只导出目标 `book_id` 中

   ```sql
   d.deleted = 0 AND d.detail_type IN (0, 1, 2, 3) AND d.from_src <> 5
   ORDER BY d.time_ms ASC, d.id ASC
   ```

   的业务流水（与标准导出口径一致）。排除软删/回收站（`deleted=1`）、系统对账行（`detail_type=4`）、退款子单/差额系统行（`from_src=5`）。`not_include`、预记、转账、借贷仍属业务流水，照常导出。已删除/系统/退款行不判断缺图、不进入导出/清单。
2. **缺图/无图定义**：`img_json` 为 `NULL`/空串/无引用/`{"s":[]}` = 无图（不列缺图、不写 `photos.csv`、不算补图冲突）；有有效引用但当前照片代对应文件不存在（或快照后消失）= 缺图，记 `missing_photos`（`reason="missing_file"`）。
3. **三类跳过均继续**：
   - 存在但不支持格式（GIF/HEIC/其他）/单张 >8 MiB/读取失败 → `unsupported_photos`（`unsupported_format` / `photo_too_large` / `read_error`）；**单张 >8 MiB 只跳过，不是整包失败、不触发 `export_limit_exceeded`**。
   - 损坏/非法 `img_json` → `invalid_refs`（脱敏，整行损坏固定向量见 §2）。
   - 全部引用都被跳过时仍产出合法零图包（`ledger.csv` + 仅表头 `photos.csv` + 无 `photos/**` 文件条目 + manifest 列明）。
4. **行号/顺序/哈希**：按业务行 `(time_ms ASC, id ASC)` 输出；每行按 `img_json` 原数组顺序判断（Skill 导出按映射行顺序/`顺序`），对实际随包图片每行重新连续编号 `1..M`；路径固定 `photos/r<数据行号>/<图片顺序>_<sha256>.<ext>`（`ext` 由魔数决定 `jpg`/`png`/`webp`）；同一图片跨行/跨顺序重复出现时各写一份，`photo_bytes` 各条目累计。
5. **空间预算唯一公式**：`required_export_bytes = ledger_csv_bytes + included_photo_bytes + 8 MiB`；`included_photo_bytes` 仅计最终写入 ZIP 的全部图片条目原始字节总和（含重复内容各条目；不含 ledger、`photos.csv`、manifest、目录条目与 ZIP 开销）。`available_bytes < required_export_bytes` 返回 `insufficient_space`，等于通过。
6. **确定性**：固定 ZIP 条目时间戳/权限/顺序；图片 Stored、文本 Deflated；给定快照 + 同一 `exported_at_ms` 两次导出字节一致。
7. **只读/临时文件/SAF**：导出无写门、无 DML、不调用 `with_writable_book_resolved_gate`；`photo_export_begin` 短 `with_conn` 取快照后释放 DB 锁，长耗时 ZIP/哈希/文件读取在无锁线程；worker 锁外写 `out_path.part` → flush/sync → 原子 rename 最终临时 ZIP；失败/取消/panic 清理 `.part` 与本次临时输出；不写 DB、不改既有照片/同步/撤销语义。SAF 保存与临时文件清理由 Dart 按 §2.7 执行。

### 4. 导入 Bridge DTO（`crates/rstar-bridge/src/api.rs` 冻结，79-B2 实现，FRB 生成物不手改）

新增独立 `PhotoImportReportDto`，**不改现有 `ImportReport`/`ImportReportDto`**。Rust storage 结构 `crates/rstar-storage/src/photo_package.rs` 返回 `PhotoImportReport`（含 `total/imported/skipped/batch_id/issues` 与 `photos_linked/photos_written/photos_reused/mode/supplemented_batch_id/supplement_id`；`supplement_id` 仅补图模式非 0，否则 0）。

```rust
pub enum PhotoImportModeDto { New, SupplementExisting }
pub enum PhotoImportStateDto { Running, Finalizing, Canceling, Done, Failed, Canceled }
pub struct PhotoImportReportDto {
    pub total: i64,
    pub imported: i64,
    pub skipped: i64,
    pub batch_id: i64,
    pub issues: Vec<CsvRowIssueDto>,
    pub photos_linked: i64,        // 成功挂到明细的图片引用数（含复用）
    pub photos_written: i64,       // 本次新写入文件数
    pub photos_reused: i64,        // 本次命中既有同内容文件数
    pub mode: PhotoImportModeDto,
    pub affected_rows: i64,        // 新导入 = imported；补图 = 本次被写入/追加图片引用的明细行数
    pub supplemented_batch_id: i64, // 仅补图模式为既有批次 id，否则 0
    pub supplement_id: i64,         // 仅补图模式为新补图操作 id，否则 0
}
pub struct PhotoImportConflictRowDto { // 补图有效引用冲突行摘要（不含账单文本）
    pub data_row: i64,             // 目标批次内数据行号（1 起）
    pub existing_photo_count: i64, // 该行解析后有效图片引用张数；NULL/空串/{"s":[]}/无引用为 0，损坏值不计入
}
pub struct PhotoImportProbeDto {   // 精确字段（只读预检；校验口径与导入相同、同错误码）
    pub total_photos: i64,
    pub total_uncompressed_bytes: i64, // 仅 photos/** 图片条目解压字节合计
    pub supplement_target_batch_id: i64,   // 当前书活跃既有批次指纹命中 id；无则 0
    pub supplement_target_row_count: i64,  // 命中的既有批次可补图明细行数；无则 0
    pub supplement_target_file_name: String,   // 命中批次的源文件名（展示用）；无则 ""
    pub supplement_target_imported_at_ms: i64, // 命中批次的导入时间 UTC 毫秒；无则 0
    pub conflict_rows: i64,                    // 命中批次中解析后至少含 1 个有效图片引用的行数
    pub conflict_items: Vec<PhotoImportConflictRowDto>, // 仅有效引用冲突行摘要，按 data_row 升序最多前 200 条
    pub invalid_img_rows: i64,                 // 含 ≥1 个非法/损坏引用或结构的行数（可与 conflict_rows 重叠）；只给总数
}
pub struct PhotoImportSessionDto {
    pub session_id: i64,
    pub supplement_target_batch_id: i64,   // New=0；SupplementExisting=预检确认目标批次 id
    pub supplement_target_row_count: i64,  // New=0；SupplementExisting=目标批次总行数
    pub supplement_target_file_name: String,   // New 为 ""
    pub supplement_target_imported_at_ms: i64, // New 为 0
}
pub struct PhotoSupplementDto {   // list_photo_supplements(batch_id) 审计/长期撤销入口
    pub supplement_id: i64,
    pub batch_id: i64,
    pub created_at_ms: i64,
    pub affected_rows: i64,
    pub source_file_name: String,
    pub undone_at_ms: Option<i64>, // None=未撤销；Some=撤销时间
}
pub struct PhotoImportProgressDto {
    pub state: PhotoImportStateDto,
    pub processed_photos: i64,
    pub total_photos: i64,
    pub processed_rows: i64,
    pub total_rows: i64,
    pub result: Option<PhotoImportReportDto>,
    pub error_code: Option<String>,
}
pub struct PhotoImportUndoReportDto {
    pub supplement_id: i64,
    pub affected_rows: i64,
    pub removed_keys: i64,
    pub removed_files: i64,
}
```

**注意**：`PhotoImportProbeDto` **只有 `invalid_img_rows` 总数，不新增 `invalid_img_items`**；`conflict_items` 仅列有效冲突行、最多 200 条，`conflict_rows` 始终是总数（200 行 → 200/200；201 行 → 201/200）。「仅列前 200 行」截断提示仅由 UI 在 `conflict_rows > 200` 时显示，恰好 200 不显示。

### 5. 导出 Bridge DTO（`crates/rstar-bridge/src/api.rs` 冻结，79-E 实现）

新增独立导出 DTO/API，不改既有 `export_csv`/`export_xlsx`/`export_photos_zip`：

```rust
pub enum PhotoExportStateDto { Running, Canceling, Finalizing, Done, Failed, Canceled }
pub struct PhotoExportProbeDto {  // 只读预检，不写文件/不 spawn/不取写门
    pub exported_at_ms: i64,    // 回显入参且与 begin 使用同一个值
    pub ledger_rows: i64,
    pub referenced_photos: i64,
    pub included_photos: i64,
    pub missing_photos: i64,
    pub unsupported_photos: i64,
    pub invalid_refs: i64,      // 损坏/非法 img_json 跳过条目数（含整行语法损坏固定 1 条）
    pub included_photo_bytes: i64, // 最终写入 ZIP 的全部图片条目原始字节总和（含重复各条目）
    pub ledger_csv_bytes: i64,
    pub required_export_bytes: i64, // ledger_csv_bytes + included_photo_bytes + 8 MiB
    pub manifest_bytes: i64,       // 与 begin 同一序列化函数、按同一 exported_at_ms 计算的最终严格 JSON 字节数
}
pub struct PhotoExportSkippedPhotoDto { // missing_photos / unsupported_photos / invalid_refs 共用结构
    pub data_row: i64,
    pub source_order: Option<i64>, // 原 img_json 引用位置（1 起）；整行语法损坏为 None
    pub source_index: Option<i64>, // 损坏/非法引用的原数组下标（0 起）；否则 None
    pub detail_id: i64,
    pub source_batch_id: i64,   // details.import_batch_id；无则 0
    pub key: String,            // 合法相对键或 ""（损坏/非法引用一律空串）
    pub reason: String,         // missing_file | unsupported_format | photo_too_large | read_error | invalid_img_json
}
pub struct PhotoExportReportDto {
    pub path: String,
    pub ledger_rows: i64,
    pub photos_included: i64,
    pub photos_skipped_missing: i64,
    pub photos_skipped_unsupported: i64,
    pub photos_skipped_invalid: i64,
    pub photo_bytes: i64,
    pub missing_photos: Vec<PhotoExportSkippedPhotoDto>,
    pub unsupported_photos: Vec<PhotoExportSkippedPhotoDto>,
    pub invalid_refs: Vec<PhotoExportSkippedPhotoDto>,
}
pub struct PhotoExportSessionDto { pub session_id: i64 }
pub struct PhotoExportProgressDto {
    pub state: PhotoExportStateDto,
    pub processed_photos: i64,
    pub total_photos: i64,
    pub processed_rows: i64,
    pub total_rows: i64,
    pub result: Option<PhotoExportReportDto>,
    pub error_code: Option<String>,
}
```

### 6. 冻结 Bridge API 签名

```rust
pub fn photo_import_probe(path: String) -> Result<PhotoImportProbeDto, BridgeError>;
pub fn photo_import_begin(
    path: String, source_file_name: String, photo_root: String, now_ms: i64, utc_offset_ms: i64,
    allow_duplicate: bool, mode: PhotoImportModeDto, available_bytes: i64,
) -> Result<PhotoImportSessionDto, BridgeError>;
pub fn photo_import_poll(session_id: i64) -> Result<PhotoImportProgressDto, BridgeError>;
pub fn photo_import_cancel(session_id: i64) -> Result<bool, BridgeError>;
pub fn cleanup_photo_import_orphans(photo_root: String, now_ms: i64) -> Result<i64, BridgeError>;
pub fn undo_photo_supplement(supplement_id: i64, now_ms: i64) -> Result<PhotoImportUndoReportDto, BridgeError>;
pub fn list_photo_supplements(batch_id: i64) -> Result<Vec<PhotoSupplementDto>, BridgeError>;

pub fn photo_export_probe(book_id: i64, utc_offset_ms: i64, exported_at_ms: i64) -> Result<PhotoExportProbeDto, BridgeError>;
pub fn photo_export_begin(
    book_id: i64, utc_offset_ms: i64, exported_at_ms: i64,
    photo_root: String, out_path: String, available_bytes: i64,
) -> Result<PhotoExportSessionDto, BridgeError>;
pub fn photo_export_poll(session_id: i64) -> Result<PhotoExportProgressDto, BridgeError>;
pub fn photo_export_cancel(session_id: i64) -> Result<bool, BridgeError>;
```

### 7. `source_file_name`、probe、会话与取消语义

1. **`source_file_name`**：由 Dart 传入系统文件选择器 `PickedFile.name`（为空回落 `_fileNameOf(path)`），**绝不是 SAF 缓存副本 basename**。Rust 只取 basename（去 `/`、`\`、控制字符、首尾空白；`.`/`..` 置空），按 Unicode 标量上限 200 字符截断，空串存 `""`。`New` 写入 `import_batches.file_name`；`SupplementExisting` 写入 `photo_supplement_ops.source_file_name`；均不从缓存路径推导。
2. **probe 只读预检**：`photo_import_probe(path)` 只读、与导入完全相同的 ZIP/安全/限额/路径/清单/魔数/SHA-256 校验、同错误码；短暂只读查询当前书活跃批次指纹填 `supplement_target_*`（无则 0/0/""/0）；逐行解析目标批次 `img_json`：`conflict_rows` = 含 ≥1 个有效引用的行数；`conflict_items` 仅列这些行、按 `data_row` 升序最多 200 条；`invalid_img_rows` = 含 ≥1 个非法/损坏引用或结构的行数（可与 `conflict_rows` 重叠）；`NULL`/空串/`{"s":[]}`/无引用不算冲突也不计 M。probe 结果只供确认页与空间预检，begin/worker 必须重新完整解析校验。
3. **`photo_export_probe`**：必填 `exported_at_ms` 并回显；`book_id` 必须存在且未删（否则 `PHOTO_EXPORT_ERR:book_not_found`）；0 行业务流水返回 `Ok(PhotoExportProbeDto{exported_at_ms, ledger_rows:0, 其余计数 0, included_photo_bytes:0, manifest_bytes:0})`，不写盘；有引用但 `CURRENT`/照片代非法 → `invalid_current_generation`，0 引用无需照片代；与 begin 共用同一最终严格 JSON 序列化函数按同一 `exported_at_ms` 计算 `manifest_bytes`；跳过清单 >5,000 或 manifest >1 MiB 或行/图数/字节/ZIP 限额超限 → 直接 `export_limit_exceeded`（不写盘、不放宽、不截断、不返回实际 N/M）。
4. **begin 调用线程只读短预检**（不写门/不写文件/不 spawn 前）：参数校验、`available_bytes >= required_photo_bytes`（导入：`total_uncompressed_bytes + 8 MiB + 32 MiB`；导出：`required_export_bytes`；严格小于才失败，等于通过）、同类型单会话并发上限 1（导入已有活跃会话返回 `import_busy`，导出已有活跃会话返回 `export_busy`）、只读短 `with_conn` 预检。导入 `New+allow_duplicate=false` 命中重复直接 `Err(CSV_ERR:duplicate:<batch_id> / XLSX_ERR:duplicate:<batch_id>)`，不 spawn/不写 staging；`SupplementExisting` 命中目标批次写入 session，若 `conflict_rows>0 || invalid_img_rows>0` 直拒 `supplement_target_has_photos`（不 spawn/不写 staging）；无匹配 `supplement_batch_not_found`。导出 begin 0 行直接 `no_ledger_rows`，不建 `.part`/不 spawn；与 probe 的 `exported_at_ms` 不一致由 Dart 在调用前返回 `exported_at_mismatch`（不写盘；bridge 也按传入值重算）。创建会话后 spawn 独立 `std::thread`，立即返回 session id；**调用线程不调用 `with_writable_book_resolved_gate`、不写文件/DB**。
5. **状态机与会话表**：`begin → Running`；导入 worker 锁外 staging 保持 `Running`；进入最终短临界区前切 `Finalizing`；`cancel` 仅 `Running → Canceling`（返回 `Ok(true)`）；worker 在条目/行边界看到取消、尚未进入最终临界区时清理 staging → `Canceled`；`Finalizing` 后取消被忽略（返回 `Ok(false)`，不中断短事务）；成功 `Done`、失败 `Failed`；终态保留 10 分钟（600,000 ms），过期或未知 session 的 poll/cancel 返回 `session_not_found`；二次取消或非 `Running` 返回 `Ok(false)` 且不改状态。导入与导出各自维护独立会话表，各自 `session_id` 从 1 起单调递增且永不复用；导出会话不占导入会话槽位，导入与导出可同时存在，只有同类型并发分别受 `import_busy` / `export_busy` 限制。
6. **取消/收尾统一映射**：`Running` 可取消；`Canceling` 禁用/隐藏取消并显示「正在取消…」；`Finalizing` 禁用并显示「正在完成写入，不能取消」；`cancel()` 返回 false 后立即 poll，按即时状态显示 `Canceling→正在取消…`、`Finalizing→正在完成`、`Done→已完成`、`Failed→失败`、`Canceled→已取消`，只有 `Canceled` 且确认无落位/DB 改动才显示取消成功。
7. **poll/cancel**：`poll` 只短暂锁会话表拷贝进度，不等待 `CONN`/写门/worker；`Done` 时 `result=Some(...)`；`Failed` 时 `error_code=Some("PHOTO_PKG_ERR:<code>")`（导出为 `PHOTO_EXPORT_ERR:<code>`）；`Canceled` 时 `error_code=Some("...:canceled")`；未终态两者 `None`。worker panic 用 `catch_unwind` 包裹，落 `Failed` + `internal_error`，尽力清理 staging/新文件并释放锁守卫，不卡死会话。

### 8. 写门、锁顺序、staging、CURRENT 与孤儿

1. **全局锁顺序**：`recovery gate`（`recovery_gate::try_read`）→ `PENDING_MIGRATION` 检查 → `CONN` 互斥锁 → `ensure_book_writable`（写门）→ 照片代写锁（扩展 `CURRENT_PUBLISH_LOCK`）→ staging 原子落位/短事务提交。**持有照片代写锁后禁止调用任何 `with_conn`/DB 入口**；`ensure_current_photos_dir`/`publish_current_generation`/`settle_current_generation` 只持 `CURRENT_PUBLISH_LOCK` 且不做 DB 调用。
2. **导入三阶段**：锁外阶段完成 ZIP 流式解析、全部安全/限额/路径/清单/魔数/SHA-256 校验、staging 写入（`<photo_root>/.import-staging/<session_id>/<sha256>.<ext>.part` → flush/sync → rename 为 staging 内容名）与进度更新，不持 `CONN`/写门/事务；最终短临界区**只调用一次 `with_writable_book_resolved_gate`**（内部已含 `CONN` 锁与写门，不再嵌套 `with_conn`/第二 gate），复检重复指纹/补图批次未改动/目标行无旧图/`CURRENT` 代数一致，取照片代写锁后原子落位到 `<CURRENT>/photos/book_<book_id>/import_<64hex>.<ext>` 并在同一短 SQLite 写事务提交；失败回滚并删除本次落位的新文件与 staging（复用既有文件保留）；`CURRENT` 变化返回 `current_generation_changed`。
3. **命名与复用**：最终名固定 `import_<64hex>.<ext>`（无 `_1`/`_ordinal` 后缀）；同名同内容复用计 `photos_reused`，同名异内容返回 `photo_storage_error` 不覆盖；同内容不同包路径只写一份，多行 `img_json` 共享引用；跨账本隔离（只写 `book_<当前书 id>`）。
4. **`import_batches.source`**：图文包新导入写 `photo_csv`（内嵌 `ledger.csv`）或 `photo_xlsx`（内嵌 `ledger.xlsx`）；标准 CSV/XLSX 直导继续写 `csv`/`xlsx`（不改冻结 `standard-ledger-v1.md`）；`from_src=4`。
5. **commit 预校验复用**：`tabular_import.rs` 拆 `prepare_commit`/`apply_prepared_commit`，旧 `commit_rows` 签名/行为零回归；图文包在最终短临界区调用一次 `prepare_commit` 得同一份 `PreparedImport`，同一短事务内提交，不二次校验/不重查映射（防 TOCTOU）。
6. **`cleanup_photo_import_orphans` / `undo_photo_supplement`**：各自**只调用一次 `with_writable_book_resolved_gate`**；`list_photo_supplements` 只读仅 `with_conn`；当前书解析沿 `current_book_id`，无未删账本返回 `no_current_book` 且零修改；`undo` 跨账本返回 `supplement_cross_book`、batch 不存在 `supplement_batch_not_found`、跨账本 `list` 同前；`now_ms` 一律由 Dart 传 UTC 毫秒用于 `undone_at_ms` 与孤儿 1h 年龄判断。
7. **孤儿清理**：只删当前书当前代 `photos/book_<id>/import_<64hex>.<ext>` 且未被任何明细（含软删/回收站）引用、不在活跃会话 `created_files`、`mtime < now_ms - 1h` 的孤儿，以及超龄非活跃 `.import-staging/<session_id>/`；不删他书/过新/正常照片。
8. **`CURRENT` 并发**：导入落位/cleanup/undo 若调用 `ensure_current_photos_dir` 必须在 `CONN`+写门之后、不反向取锁；并发 `publish_current_generation`/`settle_current_generation` 与导入落位不得死锁；变化返回 `current_generation_changed` 不跨代混写。

### 9. 重复指纹、补图、撤销与审计 schema

1. **指纹**：仅 `(book_id, ledger 源文件字节 SHA-256)`（不含 photos/manifest/包内其他字节）；默认在写任何图片前拦截重复；`allowDuplicate=true` 仅表示作为新批次再导一份，绝不用于补图。
2. **补图（`SupplementExisting`）**：仅当同 `book_id` 存在活跃（未撤销/未删除）且来源指纹等于 ledger 字节 SHA-256 的批次时允许，否则 `supplement_batch_not_found`；目标批次必须完整未改动（明细数 == 原 `imported`、无软删/拆分/合并），否则 `supplement_batch_modified`；只更新这些既有明细的 `img_json`（空映射行不处理），不插入新明细、不新建批次、不改余额/指纹/原批次统计。
3. **补图冲突**：目标行含 ≥1 个有效图片引用（`conflict_rows`）或含非法/损坏引用/结构（`invalid_img_rows`）均拒绝整包 `supplement_target_has_photos`；`NULL`/空串/`{"s":[]}`/无引用不计数。两计数可重叠；`invalid_img_rows` 只保留总数，不新增 `invalid_img_items`、不承诺展示异常行号/逐行异常；UI N 始终取 `conflict_rows` 总数，M 取 `invalid_img_rows` 总数。
4. **Schema（79-B1 迁移，幂等）**：

   ```sql
   CREATE TABLE photo_supplement_ops(
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     batch_id INTEGER NOT NULL REFERENCES import_batches(id) ON DELETE CASCADE,
     book_id INTEGER NOT NULL REFERENCES books(id) ON DELETE CASCADE,
     created_at_ms INTEGER NOT NULL,
     affected_rows INTEGER NOT NULL DEFAULT 0,
     source_file_name TEXT NOT NULL DEFAULT '',
     undone_at_ms INTEGER
   );
   CREATE TABLE photo_supplement_items(
     supplement_id INTEGER NOT NULL REFERENCES photo_supplement_ops(id) ON DELETE CASCADE,
     detail_id INTEGER NOT NULL REFERENCES details(id) ON DELETE CASCADE,
     photo_key TEXT NOT NULL,
     PRIMARY KEY(supplement_id, detail_id, photo_key)
   );
   CREATE INDEX idx_photo_supplement_ops_batch
     ON photo_supplement_ops(batch_id, id);
   CREATE INDEX idx_photo_supplement_items_supplement
     ON photo_supplement_items(supplement_id, detail_id, photo_key);
   CREATE INDEX idx_photo_supplement_items_detail
     ON photo_supplement_items(detail_id, photo_key, supplement_id);
   ```

   `photo_supplement_items.supplement_id` 关联 ops，`batch_id`/`book_id`/`detail_id` 均声明 FK；软删、补图撤销只更新业务状态/`undone_at_ms`，不触发级联，审计记录保留；仅父行物理删除时按 `ON DELETE CASCADE` 清理从属记录。`idx_photo_supplement_ops_batch` 服务批次列表（含已撤销），两个 items 索引分别服务撤销时按补图取项和跨补图保护性复检。
   每次补图在同一事务记录 ops/items 与 `created_at_ms=now_ms`、清洗后 `source_file_name`，返回 `supplement_id`；`PhotoImportReportDto.affected_rows` 补图等于受影响明细行数（新导入等于 `imported`）。
5. **撤销**：`undo_photo_supplement(supplement_id, now_ms)` 校验存在/未撤销/同当前书；单事务移除这些明细中仅由该次补图新增的键（保留原键/其他补图），写 `undone_at_ms=now_ms`（审计保留）；提交后删除不再被任何明细（含软删/回收站）引用的本次新增文件；重复撤销 `supplement_already_undone`，不存在 `supplement_not_found`；人工修改导致无法安全撤销时保护性失败不静默覆盖；`list_photo_supplements(batch_id)` 返回该批次全部记录（含已撤销，供长期审计/撤销）。

### 10. 返回分工、错误码与 l10n

1. **包级错误**：`Err(BridgeError)`，前缀 `PHOTO_PKG_ERR:<code>`（会话执行期通过 `PhotoImportProgressDto.error_code`）；`PHOTO_PKG_ERR` 至少包含：`invalid_zip`、`encrypted_zip`、`unsafe_path`、`duplicate_entry`、`file_too_large`、`too_many_entries`、`package_too_large`、`compression_ratio`、`missing_ledger`、`multiple_ledgers`、`missing_manifest`、`invalid_manifest_header`、`invalid_manifest_row`、`row_out_of_range`、`invalid_order`、`duplicate_mapping`、`missing_photo`、`orphan_photo`、`hash_mismatch`、`unsupported_photo_format`、`too_many_photos`、`photo_too_large`、`no_ledger_rows`、`invalid_current_generation`、`current_generation_changed`、`photo_storage_error`、`insufficient_space`、`canceled`、`no_current_book`、`supplement_batch_not_found`、`supplement_batch_modified`、`supplement_target_has_photos`、`supplement_not_found`、`supplement_already_undone`、`supplement_cross_book`、`import_busy`、`session_not_found`、`invalid_export_manifest`、`internal_error`。
2. **导出稳定码** `PHOTO_EXPORT_ERR:<code>`：`book_not_found`、`invalid_current_generation`、`export_limit_exceeded`、`no_ledger_rows`、`exported_at_mismatch`、`insufficient_space`、`export_busy`、`session_not_found`、`canceled`、`export_write_error`、`internal_error`。
3. **ledger 行级校验错误**沿用 `Ok(report with issues, imported=0, batch_id=0)`，issue 的 code/消息用 `CSV_ERR`/`XLSX_ERR` 前缀（由 ledger 容器决定），零文件写入。
4. **Dart l10n（79-C 实现）**：每个 `PHOTO_PKG_ERR:<code>` 与 `PHOTO_EXPORT_ERR:<code>` 一条中英文日常短句 + 未知码脱敏兜底；稳定码/内部字段只进可展开「详情/诊断信息」，主界面不出现原始错误码、`data_row`/`detail_id`/`source_batch_id` 等。`export_limit_exceeded` 固定主文案不显示实际 N/M：「导出内容超过单包上限：清单超过 1 MiB、跳过项超过 5,000，或整包行数/字节超限，没有生成文件。请减少账目或先补回缺失图片后重试；可用 .rstar 备份保存超限账本。」；`exported_at_mismatch`：「导出参数已过期，请重新导出」；`photo_too_large`：「这张图片超过 8 MB，未放入导出包」；`no_ledger_rows`：「无业务流水可导出」；未知码兜底：「导出/导入失败，请稍后重试」。
5. **§0.1 冻结高风险文案**（photo 与规则同意摘要；参数可加占位，不得改关键事实）：

| l10n key | 中文（zh） | English (en) |
|---|---|---|
| `rulesConsentSummary`（v9 基线） | 从 4 个下载服务获取官方记账规则；约每 24 小时检查一次；第三方服务能看到你的 IP 地址、请求时间与固定 App 标识；规则检查不会读取账单、账户或截图，也不会把这些内容发送给上述服务；已下载规则可离线使用；可关闭自动更新、暂停联网或撤回同意。 | Official bookkeeping rules are downloaded from four services, about once every 24 hours. Those services can see your IP address, request time and a fixed app identifier. Rule checks do not read your ledgers, accounts or screenshots or send them to those services. Downloaded rules work offline. You can turn off auto-update, pause networking, or withdraw consent. |
| `photoSupplementConflict` | 其中 {N} 行已有图片，{M} 行图片记录异常（无法读取图片记录），本包不能用于补图，可取消或作为新账单导入。 | {N} rows already have photos and {M} rows have damaged photo records (photo records could not be read). This package cannot be used to add photos to the existing import. Cancel or import it as a new ledger. |
| `photoSupplementConflictFallback` | 目标账单已有图片或图片记录异常，本包不能用于补图；可取消或作为新账单导入。 | The target ledger already has photos or damaged photo records, so this package cannot be used to add photos. Cancel or import it as a new ledger. |
| `photoSupplementInvalidPosition` | 位置未知（图片记录损坏） | Position unknown (photo record damaged) |
| `photoUndoConfirm` | 会移除本次补上的 {N} 行图片；未被其他记录引用的图片文件会从 App 删除；撤销记录会保留供审计。 | This removes the photos added to {N} rows. Image files not referenced anywhere else will be deleted from the app. The undo record is kept for audit. |
| `photoExportNoPhotos` | 账单已导出（这本账没有图片） | Ledger exported (this ledger has no photos) |
| `photoExportAllSkipped` | 账单已导出，图片 0 张，有 {X} 张未放入（查看原因） | Ledger exported with 0 photos. {X} photos were not included (view reasons). |
| `photoExportDone` | 账单已导出（放入 {X} 张图片） | Ledger exported ({X} photos included) |
| `photoExportFinalizing` | 正在完成写入，不能取消 | Finishing the write; it cannot be canceled |
| `photoExportCanceling` | 正在取消… | Canceling… |
| `photoExportPrivacy` | App 不会自动上传这个导出包；你选择保存到网盘或同步文件夹时，该位置可能按对应服务设置上传/备份。只想保留在本机请选本地文件夹。 | The app does not automatically upload this export. If you save it to cloud storage or a synced folder, that location may upload or back it up according to its service settings. Choose a local folder to keep it on this device. |

- 补图确认文案整句统一引用 `photoSupplementConflict`（不再另写第二套「（无法读取图片记录）」说明）；begin 竞争复检/无 probe 计数用 `photoSupplementConflictFallback`（不造 N/M）；`N=conflict_rows` 总数，`M=invalid_img_rows` 总数，可重叠；异常行只显示 M 总数，不显示异常行号/逐行异常；仅 `conflict_rows>200` 标「仅列前 200 行」。
- 导出明细整行 `img_json` 损坏时，把整个常规「第 K 张」片段替换为「位置未知（图片记录损坏）」/`Position unknown (photo record damaged)`，最终整句为「导出的第 N 条流水 · 位置未知（图片记录损坏） · 文件名 · 原因」，不得拼成「第 位置未知… 张」。

### 11. 公共 bridge API/DTO 评审记录（79-A 必过项）

- **评审范围**：§4–§10 的全部导入/导出 DTO 字段、Bridge 函数签名、返回分工、错误码前缀与 l10n 冻结文案、会话编号/并发/终态 10 分钟回收/panic、取消与 `Finalizing` 边界、写门/锁顺序（`recovery gate → PENDING_MIGRATION → CONN → 写门 → 照片代写锁`）、`photo_import_begin` 只读短预检与 worker 单次 `with_writable_book_resolved_gate`、导出只读无写门无 DML、补图冲突 N/M 计数与撤销/审计 schema。
- **评审结论（2026-12-21，79-A）**：**通过**。签名与 DTO 字段冻结如上；79-B1/79-B2/79-E 必须按本 ADR 实现，不得在实现卡静默改签名、DTO、错误码或状态机；确需变更按 C 级流程先改 ADR 并经 owner 确认。79-A 本身不改 Rust/bridge/App 生产代码。

## 影响

- **迁移**：新增 `photo_supplement_ops` / `photo_supplement_items` 两张表（幂等迁移）；不改既有表结构与标准导入表语义；不触碰 `standard-ledger-v1.md/.sha256` 冻结字节。
- **兼容**：旧 `export_csv`/`export_xlsx`/`export_photos_zip`、标准 CSV/XLSX 直导、`.rstar` 备份、照片云同步、回收站语义零改动；`photo-package-v1` 为新增格式，只由新 API 与 Skill 1.1.0 使用。
- **门禁/测试**：Skill 1.1.0 的 `build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py`、`self_test.py`、`test-vectors/photo-cases.json`、`check-import-skill.sh` 与 `gate.sh` 必须全绿；App/Rust 测试（79-B1/B2/E/C/D）按计划 §4 验收，全部合成数据。
- **后续卡**：79-B1（Storage 导入/补图/staging/撤销）、79-B2（Bridge 导入 API/DTO/FRB/双 ABI）、79-E（Storage+Bridge 导出）、79-C（Flutter 页面/文案/SAF）、79-D（互导往返与发布准备）。发布仍须 owner 明确请求；79-A 不建 tag/Release、不发布 SkillHub。

## 备选与否决理由

1. **复用现有 `ImportReportDto`**：被否决。现有字段被 CSV/XLSX 与旧测试/文案共用且无图片统计/补图撤销标识，改动回归面大；新增独立 `PhotoImportReportDto` 保持旧契约零改动。
2. **复用 `export_csv`/`export_xlsx`/`export_photos_zip`**：被否决。旧导出无图片清单/缺图报告/会话/取消/空间预检，旧照片 ZIP 不能导入；复用会破坏旧语义。新增独立导出 API/DTO。
3. **只做导入或保留“v1 不做导出”**：被否决（Q79-1 B 已选）；导出可与 App↔Skill 互导并再导入。
4. **缺图拒绝整包（Q79-3b A）**：未选。真实账本常缺图；已拍板跳过并列明，全部跳过仍产合法零图包。
5. **按日期/批次筛选导出（Q79-3a B/C）**：未选；固定全账本业务流水范围。
6. **OCR 从图建账（Q79-1 C）**：未选，不在时间线；不自动上传/OCR 建账，不猜映射。
7. **把单张 >8 MiB 或跳过项超限当整包失败**：否决。单张 >8 MiB 跳过并单列 `photo_too_large`；只有跳过也解决不了的行/图数/字节/ZIP/manifest/5,000 条限额才 `export_limit_exceeded`，且不截断、不产半成品。
8. **`allowDuplicate=true` 当补图**：否决。重复导入作为新批次会产生重复明细；补图走独立 `SupplementExisting`，要求 ledger 字节一致、批次完整、目标行无旧图，可撤销可审计。
9. **把损坏 `img_json` 原文/绝对路径写入 manifest**：否决。`key=""` 脱敏、整行损坏固定 1 条、不回显原值/路径/控制字符。
10. **只对导出侧强制 manifest 上限**：否决。导入与导出两侧统一强制，超限导入报 `invalid_export_manifest`，超限导出报 `export_limit_exceeded`。
