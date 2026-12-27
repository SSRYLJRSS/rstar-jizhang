# Rstar 带图片账单包导入导出规范（photo-package-v1）

- 规范版本：`photo-package-v1`
- 冻结日期：2026-12-21
- 上位依据：`ADR-0092`（导入与导出公共契约、Bridge API/DTO 与会话/锁/补图语义）、`ADR-0088`（18 列标准单表）、`ADR-0027`（UTC 毫秒与本地日历）、`ADR-0077`（历史外币快照）。
- 行尾与校验：本文件固定为 **UTF-8 无 BOM + LF（`\n`）**；同目录 `photo-package-v1.sha256` 保存原始字节的 SHA-256 校验和，严禁改写或进行 CRLF 转换。
- 范围：ZIP 图文包（带账单的图片包）的**导入制作**与**导出**共用同一格式；导入读取图片包并挂图/补图，导出从账本生成可再导入的图片包，两边可互导。

## 1. 术语与约定

- **数据行号**：标准账单的数据行序号。跳过表头与完全空行后从 `1` 开始计数；CSV 与 XLSX 语义一致，**不是**物理行号（XLSX 也不是工作表行号）。
- **图片顺序**：同一数据行内图片的展示顺序，从 `1` 开始。
- **随包图片**：最终写入 ZIP 的 `photos/**` 图片文件；导出时只包含实际可随包且通过校验的图片。
- **三类跳过清单**：导出时无法放入包的图片分别进入 `missing_photos`（缺图）、`unsupported_photos`（不可打包）、`invalid_refs`（损坏/非法图片记录）；导入与校验均以 `photos.csv` 为映射真相，不信任 `export-manifest.json` 的数组。
- **包级错误**：`PHOTO_PKG_ERR:<code>`（导入/校验）与 `PHOTO_EXPORT_ERR:<code>`（导出）；稳定错误码只用于诊断，用户主文案由 App 本地化文案表给出。
- **安全底线不可放宽**：SHA-256 必填、扩展名 + 魔数双校验、拒绝路径穿越/孤儿/加密 ZIP/符号链接/重复或大小写冲突路径；不提供“放宽校验”选项。

## 2. 包结构与顶层白名单

ZIP 根目录直接包含下列内容，**无额外顶层目录或文件**：

```text
ledger.csv                    # 二选一：严格 18 列 standard-ledger-v1 CSV
  或 ledger.xlsx              # 二选一：工作表优先「账单」（不存在则首表，旧六表拒绝）
photos.csv                    # 必填：图片对应清单（4 列；0 张图时仅表头）
photos/                       # 图片目录；零图时目录条目可缺省（存在且为空同义）
  r1/1_<sha256>.png           # 导出固定命名（见 §8.2）
  0001/receipt-1.jpg          # 导入制作包可用 4 位行号目录/安全子目录
export-manifest.json          # 导出包固定必含；导入包可选接受（见 §7）
```

- 顶层只允许 `ledger.csv` **或** `ledger.xlsx`（恰好一个）、`photos.csv`、`photos/`（零图时可缺省）与可选的 `export-manifest.json`；其他顶层文件/目录一律拒绝。
- `photos/` 目录条目可以缺省；零图包（`photos.csv` 仅表头）中 `photos/` **缺省**与**存在且为空**按同一零图语义接受。存在时不得含任何未被 `photos.csv` 引用的文件。
- `photos/` 下不允许未被 `photos.csv` 引用的孤儿文件。
- 导出包固定包含 `export-manifest.json`，且固定使用 `ledger.csv`；导入同时接受 `ledger.csv` 与 `ledger.xlsx`。

## 3. 标准账单（ledger）规则

1. `ledger.csv` / `ledger.xlsx` 的内容、18 列表头、逐列值域、缺失账户/分类/成员严拒零新建、整单原子、重复指纹语义**完全复用** `standard-ledger-v1`（同目录 `standard-ledger-v1.md`）。不得在图文包中承载 `standard-ledger-v1` 明确不往返的字段。
2. `ledger.csv` 或 `ledger.xlsx` 必须且只能存在一个，文件名固定；`ledger.xlsx` 优先读取工作表「账单」，不存在时读取首表；旧六表 XLSX 拒绝。
3. `standard-ledger-v1` 自有限额继续生效：CSV ≤64 MiB、数据行 ≤50,000；XLSX 单 XML 条目 ≤16 MiB、累计 XML ≤48 MiB、文件 ≤64 MiB、条目 ≤256，拒绝外部 DTD/Entity 与路径穿越。
4. **空账本不产包**：标准账单必须有至少 1 条业务数据行。0 行时 Skill 制作/导出脚本明确报「没有可转换的账目」并退出非 0，不产出也不保留 ZIP/空包；离线校验器对仅表头/0 行包显式拒绝并返回 `PHOTO_PKG_ERR:no_ledger_rows`；App 导出侧 0 行冻结为不导出、不产空包（probe 计数为 0，begin 直接返回 `PHOTO_EXPORT_ERR:no_ledger_rows`）。

## 4. `photos.csv`（包内图片清单）

`photos.csv` 为必填 UTF-8（容忍 BOM）CSV，LF 或 CRLF、RFC 4180；首条非空记录必须精确为 4 列：

```text
数据行号,图片顺序,图片路径,SHA256
```

| 列 | 规则 |
|---|---|
| `数据行号` | 标准账单**数据行序号**（跳过表头与完全空行后从 1 开始；CSV 与 XLSX 语义一致），必须落在 `1..数据行数`。 |
| `图片顺序` | 同一行图片展示顺序，从 `1` 开始连续递增 `1..K`；同一行可多张；同一 `(数据行号, 图片顺序)` 不得重复；无图片的行可不出现在清单。**导出时按实际随包图片每行从 1 连续重编 `1..M`**，跳过缺图/不可打包/损坏后不得断号。 |
| `图片路径` | 必须以 `photos/` 开头且相对 ZIP 根；禁止绝对路径、反斜杠、`..`/`.` 段、空段、控制字符；长度 ≤200 字符、层级 ≤6（按 `/` 分隔的段数）；必须指向包内真实文件；同一路径不得被引用两次。 |
| `SHA256` | 64 位小写十六进制，必须等于图片原始字节的 SHA-256；不匹配拒绝（`hash_mismatch`）。 |

- `photos.csv` 不得增删列或改名；空行在校验时可跳过。
- 导入/映射以 `photos.csv` 为准；`export-manifest.json` 中的数组只作审计说明，不能决定映射或缺图。

## 5. `photos/` 路径、格式与哈希

1. **路径安全**：所有 `photos/` 下的文件路径必须满足：以 `photos/` 开头；相对路径；无 `\`、绝对路径、Windows 盘符前缀、`.`/`..`/空段、控制字符（`U+0000–U+001F`、`U+007F`）；长度 ≤200 字符；层级 ≤6。
2. **格式**：v1 仅允许 **JPEG/JPG、PNG、WebP**，必须**同时**通过扩展名与魔数校验：
   - JPEG 魔数 `FF D8 FF`，扩展名 `.jpg` / `.jpeg`；
   - PNG 魔数 `89 50 4E 47 0D 0A 1A 0A`，扩展名 `.png`；
   - WebP 魔数 `RIFF....WEBP`，扩展名 `.webp`。
   - HTML/SVG/脚本改名等伪装文件拒绝（`unsupported_photo_format`）。
   - **GIF（含动图）与 HEIC/HEIF 不接受**，返回稳定码 `unsupported_photo_format`；请先用系统工具/相册转换为 JPEG/PNG/WebP 后重试（Skill 不引入第三方解码依赖）。
3. **哈希**：`SHA256` 是图片原始字节（不解码、不重编码）的 SHA-256；去 EXIF/GPS 会生成新字节，必须按新字节重新计算 SHA-256。
4. **零图**：`photos.csv` 仅表头时，`photos/` 目录条目可缺省；存在且为空按同一零图语义接受；不得含任何文件。

## 6. 安全底线与限额

### 6.1 硬限额（导入与导出同一口径）

| 项目 | 上限 |
|---|---|
| 单张图片原始字节 | ≤8 MiB（8,388,608 字节）；超过则导出**跳过**并记 `photo_too_large`，不是整包失败 |
| 随包图片总数 | ≤2,000 张 |
| `photos/**` 图片解压后总字节 | ≤128 MiB（不含 `ledger.*`、`photos.csv`、`export-manifest.json`、目录条目） |
| ZIP 文件大小 | ≤64 MiB |
| ZIP 条目数（含目录条目） | ≤2,500 |
| 三类跳过清单合计 | ≤5,000 条（`missing_photos + unsupported_photos + invalid_refs`） |
| `export-manifest.json` 最终严格 JSON 字节数 | ≤1 MiB（1,048,576 字节） |
| `ledger` 数据行数 | ≤50,000（沿用标准规范） |

### 6.2 ZIP 安全

- 拒绝非 ZIP/损坏 ZIP（`invalid_zip`）、加密或带密码 ZIP（`encrypted_zip`）、符号链接条目（`unsafe_path`）、重复或仅大小写不同的路径（`duplicate_entry`）、文件与目录路径冲突。
- 每个条目按声明大小与实际读取字节双重限制；声明与实际不符拒绝；拒绝解压后超限或条目数超限，防止 zip bomb / OOM。
- **压缩比仅约束 `photos/**` 图片条目**：解压后 >64 KiB 时要求 `uncompressed / compressed ≤ 100`，`compressed == 0 && uncompressed > 0` 直接拒绝（`compression_ratio`）。`ledger.xlsx` 内的 XML 条目（天然高压缩比）、`ledger.csv`、`photos.csv`、`export-manifest.json` 不应用 100:1 限制，但仍受各自单条/累计大小与条目数限制。
- 零图包没有任何 `photos/**` 文件条目时不检查图片压缩比。

## 7. `export-manifest.json`（导出说明与审计）

导出包固定包含 `export-manifest.json`；导入包可选接受。任何存在的 manifest 都必须满足本章节；不满足统一返回/报错 `PHOTO_PKG_ERR:invalid_export_manifest`（Skill 校验器同码并退出非 0），**导入与导出两侧统一强制**，不存在“仅导出包强制”的放宽。

### 7.1 严格 JSON 与字段

- 编码 UTF-8，**严格 JSON**：拒绝重复键、`NaN`/`Infinity`、非法转义、尾随垃圾；最终严格 JSON 字节数 ≤1 MiB。
- 字段**固定且精确**（不得缺字段或加字段）：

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
  "missing_photos": [
    {
      "data_row": 1,
      "source_order": 1,
      "source_index": null,
      "detail_id": 12,
      "source_batch_id": 3,
      "key": "book_1/x.jpg",
      "reason": "missing_file"
    }
  ],
  "unsupported_photos": [
    {
      "data_row": 1,
      "source_order": 2,
      "source_index": null,
      "detail_id": 12,
      "source_batch_id": 3,
      "key": "book_1/y.gif",
      "reason": "unsupported_format"
    }
  ],
  "invalid_refs": [
    {
      "data_row": 1,
      "source_order": null,
      "source_index": null,
      "detail_id": 12,
      "source_batch_id": 3,
      "key": "",
      "reason": "invalid_img_json"
    }
  ]
}
```

字段口径：

- `format` 固定 `"photo-package-v1"`；`kind` 固定 `"export"`；`ledger_file` 固定 `"ledger.csv"`；`exported_at_ms` 为 `i64`（UTC 毫秒）。
- `ledger_rows` = 实际导出标准账单的数据行数；`photos_included` = 实际写入 `photos.csv` 的图片条目数（= 随包图片数）。
- `photo_bytes` = 最终写入 ZIP 的**全部图片条目原始字节总和**；同一内容在多行/多顺序重复出现时**按各条目分别计入**（非去重后的唯一字节数）。
- `missing_count` = `len(missing_photos)`；`unsupported_count` = `len(unsupported_photos)`；`invalid_refs` 的条数以数组长度为准，不另设字段。
- 三类跳过合计 `missing_count + unsupported_count + len(invalid_refs) ≤ 5,000`。
- 每个跳过项固定 7 字段：`data_row`、`source_order`、`source_index`、`detail_id`、`source_batch_id`、`key`、`reason`：
  - `data_row`：`1..ledger_rows` 的导出数据行号（与 `photos.csv`/导入一致）。
  - `source_order`：`Option<i64>`，原 `img_json` 数组中的引用位置（1 起，整数上界 `I64_MAX`）；仅审计说明，`photos.csv` 不使用；整行语法损坏时为 `null`。
  - `source_index`：`Option<i64>`，非法/损坏引用可确定原数组下标时 0 起（整数上界 `I64_MAX`）；整行语法损坏时为 `null`。
  - `detail_id` / `source_batch_id`：`Option<i64>`，用户本机数据库标识（`source_batch_id=0` 表示无导入批次）；Skill 侧无 DB 标识时为 `null`。
  - `key`：仅在引用为**合法相对键**时写原相对键（如 `book_1/x.jpg`）；损坏/非法引用一律写空串 `""`，**绝不写原始 `img_json` 内容、绝对路径、设备路径或控制字符**。
  - `reason`：固定枚举 `missing_file`（只在 `missing_photos`）、`unsupported_format` / `photo_too_large` / `read_error`（只在 `unsupported_photos`）、`invalid_img_json`（`invalid_refs`；非法元素的固定原因也可以是 `read_error` / `unsupported_format`）。
- 不包含金额、备注、账户、商户等业务文本。

### 7.2 固定损坏向量

- **整行 `img_json` 语法损坏**固定产出**恰好 1 条** `invalid_refs`：`key=""`、`source_order=null`、`source_index=null`、`detail_id`/`source_batch_id` 按 App 侧实际或 Skill 侧 `null`、`reason="invalid_img_json"`；不写原值。该行不再产生其他缺图/不可打包/损坏项。
- 单个非法数组元素写入 `invalid_refs`（可确定的 `source_order`/`source_index` 保留，`key=""`，`reason` 为固定枚举）。
- `NULL` / 空串 / 无引用 / `{"s":[]}` 表示**本来无图**：不列入缺图、不写 `photos.csv`、不报错、不算补图冲突。

### 7.3 导出限额与空账本

- 业务行 >50,000、随包图片 >2,000、解压总图字节 >128 MiB、ZIP >64 MiB、条目 >2,500、跳过项合计 >5,000 或最终严格 JSON >1 MiB → 统一返回 `PHOTO_EXPORT_ERR:export_limit_exceeded`；**不写半成品、不放宽、不截断**。
- `photo_export_probe`/`photo_export_begin` 共用同一最终严格 JSON 序列化函数与同一 `exported_at_ms` 计算 `manifest_bytes`；超限在 probe/begin 预检即失败，不返回实际 N/M 计数。单张 >8 MiB 只跳过并记 `photo_too_large`，不触发 `export_limit_exceeded`。
- **空账本（0 行业务流水）不导出、不产空包**：probe 回显 `exported_at_ms` 且其余计数为 0，不写盘；begin 直接返回 `PHOTO_EXPORT_ERR:no_ledger_rows`，不创建 `.part`、不 spawn；Skill 导出脚本报「没有可转换的账目」并退出非 0，不产出 ZIP；离线校验器遇到仅表头/0 行 ledger 返回 `PHOTO_PKG_ERR:no_ledger_rows`。

## 8. 导出契约

### 8.1 导出范围与排序

仅导出目标 `book_id` 中满足下列条件的业务流水，按 `d.time_ms ASC, d.id ASC` 排序（与标准导出口径一致）：

```sql
d.book_id = ?1
AND d.deleted = 0
AND d.detail_type IN (0, 1, 2, 3)
AND d.from_src <> 5
ORDER BY d.time_ms ASC, d.id ASC
```

- 排除：软删/回收站行（`deleted=1`）、系统对账行（`detail_type=4`）、退款子单/差额系统行（`from_src=5`）。
- `not_include`（不计收支）、预记、转账、借贷等业务流水照常导出并由标准 18 列表达。
- 已删除/系统/退款行的 `img_json` 不判断缺图、不进入导出或任何清单。

### 8.2 导出包固定结构、行号与命名

1. 固定输出 `ledger.csv`：18 列 standard-ledger-v1、UTF-8 BOM + CRLF，与标准 CSV 导出同序列化（不产出 `ledger.xlsx`）。
2. `photos.csv`：4 列，按 `(数据行号, 图片顺序)` 升序；**图片顺序按实际随包图片每行从 1 连续重编 `1..M`**；原始引用位置只在 manifest 的可空 `source_order` 记录，绝不把原顺序写进 `photos.csv`。
3. 图片路径固定为 `photos/r<数据行号>/<图片顺序>_<sha256>.<ext>`，`ext` 由文件魔数决定为 `jpg` / `png` / `webp`；`<sha256>` 是该条目原始字节的 64 位小写十六进制。
4. 同一图片在多个行/顺序重复出现时，按各自条目各写一份，保持 `(数据行号, 图片顺序)` 唯一、连续、无断号与往返顺序/哈希不变；`photo_bytes` 重复计入各条目。
5. `photos.csv` 路径长度/层级/字符安全与导入规则相同；无孤儿、无越界。
6. 固定 ZIP 条目时间戳/权限/顺序；同一快照 + 同一 `exported_at_ms` 两次导出**字节一致**（图片 Stored，文本 Deflated，固定顺序与权限）。

### 8.3 三类跳过与继续策略

- 每行按 `img_json` 原数组顺序逐一判断；跳过缺图/不可打包/损坏项后，对实际随包图片重新连续编号 `1..M`。
- **缺图（`missing_photos`）**：`img_json` 记着有效引用，但当前照片代对应文件不存在（或快照后文件消失）→ `reason="missing_file"`，`key` 写合法原相对键。
- **不可打包（`unsupported_photos`）**：文件存在但格式不支持（GIF/HEIC/其他）、单张 >8 MiB（`photo_too_large`）或读取失败（`read_error`）→ 跳过并写入该数组；不在包内放非法文件。
- **损坏/非法记录（`invalid_refs`）**：`img_json` 语法损坏、结构非法或引用非法（绝对路径/穿越/控制字符）→ 跳过并脱敏（`key=""`），整行损坏固定 1 条（§7.2）。
- **单张 >8 MiB 不触发 `export_limit_exceeded`**；三类单条跳过都不使整包失败。
- 全部引用都被跳过时仍产出合法**零图包**：`ledger.csv` + 仅表头 `photos.csv` + 无 `photos/**` 文件条目（`photos/` 空目录可缺省）+ manifest 列明三类跳过。

### 8.4 导出空间预算与执行边界

- 空间预检唯一公式：`required_export_bytes = ledger_csv_bytes + included_photo_bytes + 8 MiB`；`included_photo_bytes` 是最终写入 ZIP 的全部图片条目原始字节总和（含重复内容各条目，非去重后唯一字节；不含 ledger、`photos.csv`、manifest、目录条目与 ZIP 头/压缩开销）。
- App 导出为只读操作：无写门、无 DML；在 `photo_export_begin` 后短 `with_conn` 构建快照即释放 DB 锁，长耗时 ZIP/哈希/文件读取在无锁线程；不写 DB、不改变余额/指纹/批次/撤销语义；不修改/删除既有照片或同步状态。
- worker 锁外流式写入 `out_path.part` → flush/sync → 原子 `rename` 为最终临时 ZIP；取消/失败/panic 清理 `.part` 与本次临时输出，零残留。进入 `Finalizing` 前可取消；`Finalizing` 后取消被忽略。
- 导出结果仅写 App 临时目录；Dart 通过 SAF 保存到用户选择位置。SAF 取消保存不等于导出失败（提示「没有保存文件」，可重新导出/再选位置）；成功保存后清理临时文件。
- 导出包去向文案固定两段式：「App 不会自动上传这个导出包；你选择保存到网盘或同步文件夹时，该位置可能按对应服务设置上传/备份。只想保留在本机请选本地文件夹。」

## 9. 导入、重复指纹与补图

### 9.1 导入事务与返回分工

- 导入前完整校验 ZIP 安全/限额/路径/清单/魔数/SHA-256/账单兼容性；包级错误返回 `PHOTO_PKG_ERR:<code>`，不写文件/DB。
- `ledger` 行级校验错误沿用 `CSV_ERR:<code>` / `XLSX_ERR:<code>`（`Ok(report with issues)`，`imported=0`、`batch_id=0`），零文件写入。
- **重复指纹**仅以标准账单源文件字节 SHA-256 判定（`book_id` + ledger 文件字节 SHA-256；不含 photos、manifest 或其他包内字节）；默认在写任何图片前拦截重复，返回既有重复错误（`CSV_ERR:duplicate:<batch_id>` / `XLSX_ERR:duplicate:<batch_id>`）；`allowDuplicate=true` 只表示“明知重复仍作为新批次再导入一份”，不是补图。
- 新导入写 `from_src=4`、`import_batches.source` 为 `photo_csv`（内嵌 `ledger.csv`）或 `photo_xlsx`（内嵌 `ledger.xlsx`）；标准 CSV/XLSX 直导继续写 `csv`/`xlsx`。

### 9.2 补图（SupplementExisting）与撤销

- 先导入标准 CSV/XLSX，再导入内嵌**字节完全相同** ledger 的图文包，可走显式 `PhotoImportMode::SupplementExisting`：不新增明细/批次，只更新既有明细的 `img_json`（空映射行不处理），不改余额/指纹/原批次统计。
- 仅当同 `book_id` 存在活跃（未撤销/未删除）且来源指纹等于 ledger 字节 SHA-256 的批次时允许，否则 `supplement_batch_not_found`；目标批次必须完整未改动（明细数等于原 `imported`、无软删/拆分/合并改动），否则 `supplement_batch_modified`。
- **补图冲突预检**（写死）：目标行含 ≥1 个有效图片引用（`conflict_rows`）或含非法/损坏引用/结构（`invalid_img_rows`）均拒绝整包 `supplement_target_has_photos`；`NULL`/空串/`{"s":[]}`/无引用不算冲突（`existing_photo_count=0`）。
  - `conflict_rows` = 解析后至少含 1 个有效图片引用的行数（总数，可 >200）；`conflict_items` 仅列这些有效冲突行（`data_row`、`existing_photo_count`），按 `data_row` 升序最多前 200 条；不新增 `invalid_img_items`。
  - `invalid_img_rows` = 含 ≥1 个非法/损坏引用或结构的行数（可与 `conflict_rows` 重叠）；只给总数，不提供异常行明细/行号。
  - 两计数任一 >0 即拒绝补图；成功/失败计数口径：200 个有效冲突行 → `conflict_rows=200` 且 `conflict_items.len()=200`；201 个 → `conflict_rows=201` 且 `conflict_items.len()=200`。截断提示「仅列前 200 行」仅由 UI 在 `conflict_rows>200` 时显示，恰好 200 不显示。
  - `PhotoImportMode::New` + `allowDuplicate=true` 是“仍然再导入一份（新增重复明细）”，绝不复用为补图。
- **审计与撤销**：每次补图在同一事务记录 `photo_supplement_ops` / `photo_supplement_items`（批次 id、`book_id`、受影响行数、新增照片键、`created_at_ms=now_ms`、清洗后的 `source_file_name`）；`undo_photo_supplement(supplement_id, now_ms)` 在单次写门闭包内校验同当前书（跨账本 `supplement_cross_book`），仅移除本次补图新增的 `img_json` 键（保留原键/其他补图），标记 `undone_at_ms=now_ms`（审计记录保留），提交后删除不再被任何明细（含软删/回收站）引用的本次新增文件；重复撤销 `supplement_already_undone`，不存在 `supplement_not_found`；人工修改导致无法安全撤销时保护性失败。
  - 表结构冻结见 ADR-0092 §9.4：`photo_supplement_items.supplement_id` 关联 ops，`batch_id`/`book_id`/`detail_id` 声明 FK 且父行物理删除时 `ON DELETE CASCADE`；软删与撤销保留审计、不触发级联。索引覆盖批次列表（`batch_id, id`）、按补图取项（`supplement_id, detail_id, photo_key`）与跨补图复检（`detail_id, photo_key, supplement_id`）。

## 10. 公共 API / DTO、错误码与会话边界

完整精确的 Rust DTO 字段、Bridge API 签名、状态机、写门/锁顺序与失效回收规则见 `ADR-0092`（`docs/adr/ADR-0092-standard-photo-ledger-package.md`，已冻结并评审通过）；规范侧只约束文件与数据语义：

- 导入 API：`photo_import_probe`、`photo_import_begin`、`photo_import_poll`、`photo_import_cancel`、`cleanup_photo_import_orphans`、`undo_photo_supplement`、`list_photo_supplements`。
- 导出 API：`photo_export_probe(book_id, utc_offset_ms, exported_at_ms)`、`photo_export_begin(...)`、`photo_export_poll`、`photo_export_cancel`；新增独立 DTO，不改既有 `export_csv`/`export_xlsx`/`export_photos_zip`。
- 状态：`PhotoImportStateDto` / `PhotoExportStateDto` 均为 `Running`、`Finalizing`、`Canceling`、`Done`、`Failed`、`Canceled`；`Running` 可取消，`Canceling` 显示「正在取消…」，`Finalizing` 显示「正在完成写入，不能取消」并忽略取消。
- **会话表**：导入与导出各自独立，各自 `session_id` 从 1 起单调递增且永不复用；导出不占导入槽位，导入与导出可并行，仅同类型并发分别返回 `import_busy` / `export_busy`。
- **稳定错误码**：
  - `PHOTO_PKG_ERR:<code>`：`invalid_zip`、`encrypted_zip`、`unsafe_path`、`duplicate_entry`、`file_too_large`、`too_many_entries`、`package_too_large`、`compression_ratio`、`missing_ledger`、`multiple_ledgers`、`missing_manifest`、`invalid_manifest_header`、`invalid_manifest_row`、`row_out_of_range`、`invalid_order`、`duplicate_mapping`、`missing_photo`、`orphan_photo`、`hash_mismatch`、`unsupported_photo_format`、`too_many_photos`、`photo_too_large`、`no_ledger_rows`、`invalid_current_generation`、`current_generation_changed`、`photo_storage_error`、`insufficient_space`、`canceled`、`no_current_book`、`supplement_batch_not_found`、`supplement_batch_modified`、`supplement_target_has_photos`、`supplement_not_found`、`supplement_already_undone`、`supplement_cross_book`、`import_busy`、`session_not_found`、`invalid_export_manifest`、`internal_error`。
  - `PHOTO_EXPORT_ERR:<code>`：`book_not_found`、`invalid_current_generation`、`export_limit_exceeded`、`no_ledger_rows`、`exported_at_mismatch`、`insufficient_space`、`export_busy`、`session_not_found`、`canceled`、`export_write_error`、`internal_error`。
- 锁顺序固定：`recovery gate → PENDING_MIGRATION → CONN → 写门 → 照片代写锁 → staging 原子落位/短事务`；持有照片代写锁后不得调用任何 `with_conn`/DB 入口。导入 worker 最终短临界区只调用一次 `with_writable_book_resolved_gate`；导出只读无写门、无 DML。

## 11. 转换 Skill（1.1.0）三列映射与脚本

### 11.1 固定三列映射模板

用户不手写 `photos.csv`，而填写固定 3 列映射模板 `templates/photo-mapping-template.csv`（UTF-8，首行表头精确）：

```csv
数据行号,图片路径,顺序
```

- `数据行号`：标准账单数据行从 1 起（跳过表头与空行）。
- `图片路径`：相对于 `--photos-dir` 的文件路径（同目录文件名或安全子目录）；禁止 `..`/绝对路径/反斜杠/控制字符；长度 ≤200 字符、层级 ≤6。
- `顺序`：该行内图片顺序。

### 11.2 导入制作：`build_photo_package.py`

```sh
python3 scripts/build_photo_package.py \
  --ledger path/to/standard-ledger.csv \
  --mapping path/to/photo-mapping.csv \
  --photos-dir path/to/photos \
  --ledger-context path/to/book-context.v1.json \
  --out path/to/photo-package.zip \
  [--strip-metadata]
```

- 校验 ledger 为标准 18 列且至少 1 条数据行（0 行报「没有可转换的账目」、非 0、不产出/不保留 ZIP）。
- 校验 3 列表头、数据行号在 `1..N`、每行顺序连续 `1..K`、无重复映射、路径安全、文件存在且扩展名+魔数合法（JPEG/PNG/WebP）、单张 ≤8 MiB、总数 ≤2,000、解压总量 ≤128 MiB、ZIP ≤64 MiB、条目 ≤2,500、`photos/**` 压缩比限制、计算 SHA-256。
- 图片写入包内 `photos/<4 位行号>/<原文件名>`；同一输出路径重名冲突**直接拒绝**、不自动重命名、不加冲突后缀。
- `--strip-metadata`（默认关，建议敏感截图开启）：不修改原图，在输出副本中移除 JPEG APP1 EXIF/XMP、PNG `eXIf`、WebP EXIF/XMP 后重新计算 SHA-256；无法安全解析的文件拒绝该选项并报错（不静默保留元数据）。去元数据**不等于内容脱敏**（截图画面仍可能含姓名、单号）。
- 只读输入、写输出 ZIP；确定性时间戳；错误脱敏（不打印金额/备注/绝对路径，可打印行号/错误码）；退出码 0/1/2。

### 11.3 导出制作：`export_photo_package.py`

```sh
python3 scripts/export_photo_package.py \
  --ledger path/to/standard-ledger.csv \
  --photos-dir path/to/photos \
  --mapping path/to/photo-mapping.csv \
  --ledger-context path/to/book-context.v1.json \
  --out path/to/export-package.zip \
  [--exported-at-ms <i64>]
```

- 输入为任意标准 18 列 CSV/XLSX；输出固定写 `ledger.csv`（输入 CSV 按标准校验重写 UTF-8 BOM + CRLF；输入 XLSX 规范转为标准 CSV 后写 `ledger.csv`）、`photos.csv`、`photos/r<数据行号>/<图片顺序>_<sha256>.<ext>`、`export-manifest.json`（`kind:"export"`）。
- 0 行业务流水报「没有可转换的账目」、退出非 0、不产出 ZIP/半成品。
- 映射语义：每个数据行按映射行顺序/`顺序` 处理；`图片路径` 为空表示**整行图片记录损坏**，固定产出 1 条 `invalid_refs`（两位置 `null`、`key=""`、`reason="invalid_img_json"`）；不安全路径（绝对路径/控制字符/穿越等）写 `invalid_refs` 且 `key=""`、错误输出不回显原路径；文件不存在写 `missing_photos`（`missing_file`）；存在但格式不支持/单张 >8 MiB/读取失败写 `unsupported_photos`（`unsupported_format`/`photo_too_large`/`read_error`）；`顺序` 填入 `source_order`（可空），`source_index` 与 `detail_id`/`source_batch_id` 均为 `null`。
- `photos.csv` 的 `图片顺序` 按实际随包图片每行从 1 连续重编 `1..M`；`photo_bytes` 含重复条目；全部被跳过仍产出合法零图包。
- 跳过合计 >5,000 或最终严格 JSON >1 MiB 或行/图数/字节/ZIP 限额超限 → 报 `export_limit_exceeded`、退出非 0、无 ZIP/半成品（不截断、不放宽）。
- 默认 `--exported-at-ms 0`，给定同一输入与同一 `exported_at_ms` 输出字节确定。

### 11.4 校验：`validate_photo_package.py`

```sh
python3 scripts/validate_photo_package.py path/to/package.zip \
  --ledger-context path/to/book-context.v1.json
```

- 只读离线校验 ZIP 结构/限额/路径/魔数/哈希/行号/顺序/孤儿/ledger 兼容性；ledger 必须为标准 18 列且至少 1 条数据行，仅表头/0 行返回 `PHOTO_PKG_ERR:no_ledger_rows`；损坏 deflate 等不可读成员返回 `PHOTO_PKG_ERR:invalid_zip`；零图时 `photos/` 缺省与空目录同义；兼容导入制作包与导出包。
- 可选 `export-manifest.json` 存在时强制严格 JSON、≤1 MiB、固定字段/类型、三类跳过项 ≤5,000、空位置/脱敏 `key` 与整行损坏固定向量；`source_order`/`source_index` 必须满足 i64 上界，深嵌套等解析失败同样按非法 manifest 处理；不满足报 `PHOTO_PKG_ERR:invalid_export_manifest`。
- 必须带完整严格 `--ledger-context <ctx.json>`（`rstar-book-context.v1`）；输出单行紧凑 JSON：成功为 `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`，失败为 `"ok":false,"mode":"strict_context","deliverable":false` 且 `errors` 非空；退出码 0 成功、1 数据不合法、2 用法/严格 context/IO 错误；缺 `--ledger-context` 退出 2 并输出 `context_required`，不输出 `ok:true`；只读不改输入。严格输出合同见 Skill `references/book-context-v1.md`。

### 11.5 AI 读图映射与隐私边界

- 图片与账单行的对应关系默认由用户手工填写 3 列模板，或由**本地模型**读取图片填写；不确定行号就询问/人工核对，不让 AI 猜。
- 使用云端 AI 读图/整理前必须取得用户**显式同意**后才上传图片；**禁止默认上传真实截图**；Skill 的 Python 脚本本身零联网。
- 示例与教程只用合成数据；真实账单、截图、原库、附件、个人路径、令牌不进提交、文档、对话或第三方服务。
- 原图导入 App 后会保存在本机；若用户已开启云盘照片同步，会按现有设置上传，可在确认前跳转关闭。导出包不会自动上传；保存到网盘/同步文件夹时由对应服务设置决定是否上传/备份。

## 12. 高风险文案冻结（photo 与规则同意摘要）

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

规则：`N` 始终取 `conflict_rows` 总数（不是 `conflict_items` 长度），`M` 取 `invalid_img_rows` 总数，两者可重叠；异常行只显示 M 总数，不显示异常行号或逐行异常。导出明细整行 `img_json` 损坏时，把整个常规「第 K 张」片段替换为「位置未知（图片记录损坏）」/`Position unknown (photo record damaged)`，最终整句为「导出的第 N 条流水 · 位置未知（图片记录损坏） · 文件名 · 原因」，不得拼成「第 位置未知… 张」。

## 13. 合成示例

Skill 包内提供全部为合成数据的示例：`examples/sample-ledger.csv`、`examples/photo-mapping-sample.csv`、`examples/photos-sample/`（极小 PNG/JPEG/WebP）与 `examples/photo-package-sample.zip`。示例命令（在 Skill 根目录执行）：

```sh
python3 scripts/validate_photo_package.py examples/photo-package-sample.zip \
  --ledger-context examples/sample-ledger-context.json
python3 scripts/build_photo_package.py \
  --ledger examples/sample-ledger.csv \
  --mapping examples/photo-mapping-sample.csv \
  --photos-dir examples/photos-sample \
  --out build/photo-package-sample.zip \
  --ledger-context examples/sample-ledger-context.json
```

## 14. 版本与不做项

- 本规范只定义 `photo-package-v1`；任何字段/值域变更需新 ADR 与新版本号，不静默扩展 v1。
- 不做：GIF/HEIC/任意扩展名、加密 ZIP、符号链接、OCR 从图片建账、AI 自动猜测映射、修改/压缩原图、放宽校验、截断超限导出、空账本产包、把缺图当无图、把单张 >8 MiB 当整包失败、回显损坏 `img_json` 原文/绝对路径/控制字符。
