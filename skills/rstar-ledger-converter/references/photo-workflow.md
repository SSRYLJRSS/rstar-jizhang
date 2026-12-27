# 带图片账单包（图文包）小白流程

这份说明教你用本 Skill 在本机把“标准账单 + 图片”打包成 R星记账可导入的 ZIP，或从标准账单导出同格式的导出包。全程只用本地 Python 脚本，不联网、不上传，也不会修改你的原始账单和原图。

> 先把隐私底线说清楚：不要用真实账单、真实截图做示例或发给云端 AI。教程里的示例全部是合成数据。真实截图可能含姓名、单号、商户或地址；删掉 EXIF/GPS 也不等于画面内容已脱敏。

## 你需要准备什么

1. **标准账单**：`standard-ledger-v1` 的 18 列 CSV/XLSX，或 `standard-ledger-v2` 的 29 列 CSV/XLSX（含首行 `#rstar-standard-ledger-v2` 标记，可先用本 Skill 的转换/校验流程得到）。确认文件已经定稿、不再改动——之后若要“补图”，需要账单文件与首次导入时逐字节完全一致。
2. **图片目录**：把要打包的 JPEG / PNG / WebP 放进一个文件夹（可以再分安全子目录）。不要放 GIF、HEIC/HEIF、网页或脚本文件。
3. **映射表**：复制 [templates/photo-mapping-template.csv](../templates/photo-mapping-template.csv)，固定 3 列：

   ```csv
   数据行号,图片路径,顺序
   1,receipt-1.png,1
   2,receipt-2.jpg,1
   ```

   - `数据行号`：标准账单的数据行序号，跳过表头和空行后从 1 开始（不是 Excel 的行号）。v2 中退款子单/退款差额也占数据行号；只有 `普通` 行允许挂图，指向退款行会整包拒绝并报 `photo_row_not_allowed`。
   - `图片路径`：相对于 `--photos-dir` 的路径，只能是同目录文件名或安全子目录；不要写绝对路径、反斜杠或 `..`。
   - `顺序`：同一行里图片的展示顺序，必须从 1 连续（1、2、3……），不能跳号或重复。
   - 同一行可以有多张图片，写成多行；没有图片的行不用写。
   - 不确定某张图属于哪一行时，请问用户或人工核对，**不要让 AI 猜**。

## 5 步操作

### 第 1 步：先把账单转成标准 v1/v2 并定稿

按 [SKILL](../SKILL.source.md) 的转换流程生成标准 18 列 v1 或 29 列 v2 CSV/XLSX，并用 `validate_ledger_table.py` 加上完整严格 `--ledger-context` 校验到 0 错。之后保存好，不要再改这份账单（以后补图需要原文件字节一致）；后续图文包制作与校验也都要带同一份严格 context（格式见 [references/book-context-v1.md](book-context-v1.md)，可用 `scripts/make_book_context.py` 向导生成）。

### 第 2 步：准备图片和 3 列映射表

把图片放进 `photos-dir`；按上面的说明填写映射表。图片格式只接受 **JPEG/JPG、PNG、WebP**，单张不超过 8 MiB，总数不超过 2,000 张。

### 第 3 步：（可选）去掉 EXIF/GPS 元数据

敏感截图建议开启 `--strip-metadata`。脚本不会改原图，只在输出副本中移除：

- JPEG 的 APP1 EXIF / XMP 段；
- PNG 的 `eXIf` 块；
- WebP 的 EXIF / XMP 块。

脚本会按新字节重新计算 SHA-256；如果文件结构无法安全解析，会拒绝并报错，不会悄悄保留元数据。

再次提醒：去元数据只去掉文件里的隐藏信息，**截图画面里的姓名、单号、二维码仍可能存在**，分享前请人工检查。

### 第 4 步：生成并校验包

在 Skill 根目录运行（PowerShell / CMD 用 `py -3` 与 `\` 路径，macOS/Linux 用 `python3` 与 `/` 路径；以下全部为可复制单行命令，不依赖 POSIX 续行）。所有命令都必须带完整严格 `--ledger-context`；缺 context 退出码 `2` 并输出 `context_required` 紧凑 JSON，不产出 ZIP/半成品。先确保 `work/` 存在（PowerShell `New-Item -ItemType Directory -Force work | Out-Null`，CMD `mkdir work`，macOS/Linux `mkdir -p work`）。

PowerShell：

```powershell
py -3 scripts\build_photo_package.py --ledger examples\sample-ledger.csv --mapping examples\photo-mapping-sample.csv --photos-dir examples\photos-sample --out work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\export_photo_package.py --ledger examples\sample-ledger.csv --photos-dir examples\photos-sample --mapping examples\photo-mapping-sample.csv --out work\photo-export.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-export.zip --ledger-context examples\sample-ledger-context.json
```

CMD：

```bat
py -3 scripts\build_photo_package.py --ledger examples\sample-ledger.csv --mapping examples\photo-mapping-sample.csv --photos-dir examples\photos-sample --out work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\export_photo_package.py --ledger examples\sample-ledger.csv --photos-dir examples\photos-sample --mapping examples\photo-mapping-sample.csv --out work\photo-export.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-export.zip --ledger-context examples\sample-ledger-context.json
```

macOS / Linux：

```sh
python3 scripts/build_photo_package.py --ledger examples/sample-ledger.csv --mapping examples/photo-mapping-sample.csv --photos-dir examples/photos-sample --out work/photo-import.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/export_photo_package.py --ledger examples/sample-ledger.csv --photos-dir examples/photos-sample --mapping examples/photo-mapping-sample.csv --out work/photo-export.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/validate_photo_package.py work/photo-import.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/validate_photo_package.py work/photo-export.zip --ledger-context examples/sample-ledger-context.json
```

把上面的 `examples\...` / `examples/...` 换成自己的标准账单、映射和图片目录即可；`--strip-metadata` 是 build 的可选参数（不修改原图，只在输出副本移除 JPEG APP1 EXIF/XMP、PNG `eXIf`、WebP EXIF/XMP，无法安全解析则拒绝）；`--exported-at-ms 1766300000000` 是 export 的可选参数。

**v1 与 v2 自动识别**：内嵌账本是 18 列 v1 时产出 `photo-package-v1`；是版本标记 + 29 列 v2 时产出 `photo-package-v2`。build 保留原始账本字节写入包内；export 固定写 `ledger.csv`，v2 为 UTF-8 BOM + `#rstar-standard-ledger-v2` + CRLF + 29 列 + CRLF 数据行，manifest `format` 为 `photo-package-v2`（v1 行为与字节不变）。v2 映射/跳过项的 `数据行号` 是完整 v2 数据行号（含退款行占号），只有 `普通` 行可挂图；退款行 `img_json` 在导出时忽略，映射到退款行直接报 `photo_row_not_allowed` 且不产 ZIP。未知版本标记报 `standard_ledger_version_unsupported`；manifest `format` 与账本版本不一致报 `invalid_export_manifest`。

精确成功输出（退出码 `0`，单行紧凑 JSON）：

- build：`{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}`
- export：`{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}`
- validate：`{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`
- 缺 `--ledger-context`（build/export/validate 与 `validate_ledger_table.py` 通用）：退出码 `2`，stdout 精确输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}`；build/export 不创建输出 ZIP 或 `.part`。
- 内容错误：退出码 `1`，输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[...]}`（`errors` 非空，例如 `PHOTO_PKG_ERR:invalid_zip`、`PHOTO_PKG_ERR:hash_mismatch`、`PHOTO_PKG_ERR:unsafe_path`），不输出 `ok:true`、不留半成品。

**做导入包**（给 App「导入带图片的账单包（ZIP）」用）的通用单行模板：

```sh
python3 scripts/build_photo_package.py --ledger path/to/standard-ledger.csv --mapping path/to/photo-mapping.csv --photos-dir path/to/photos --ledger-context path/to/book-context.v1.json --out path/to/photo-package.zip [--strip-metadata]
```

**做导出包**（带 `ledger.csv`、`photos.csv`、`photos/` 与 `export-manifest.json`）的通用单行模板：

```sh
python3 scripts/export_photo_package.py --ledger path/to/standard-ledger.csv --photos-dir path/to/photos --mapping path/to/photo-mapping.csv --ledger-context path/to/book-context.v1.json --out path/to/export-package.zip [--exported-at-ms <i64>]
```

- 导出包的映射表同样用 3 列。`图片路径` 留空表示“这一行的图片记录已损坏”：包内不会放原值，只会在 `export-manifest.json` 的 `invalid_refs` 里记 1 条脱敏记录（`key` 为空、两个位置为 `null`、`reason` 为 `invalid_img_json`）。
- 图片文件不存在 → 跳过并记入 `missing_photos`（`missing_file`）。
- 文件存在但格式不支持（GIF/HEIC/其他）、单张超过 8 MiB 或读不了 → 跳过并记入 `unsupported_photos`（`unsupported_format` / `photo_too_large` / `read_error`）。
- 路径非法（绝对路径、`..`、控制字符等）→ 跳过并记入 `invalid_refs`，`key` 写空串，**不把原路径写进包或错误输出**。
- `photos.csv` 里的 `图片顺序` 会按实际放进包的图片，每行重新从 1 连续编号；原来的顺序只记在 `export-manifest.json` 的 `source_order` 里。
- 全部图片都被跳过时，仍会生成合法的零图包（账单 + 仅表头的 `photos.csv` + `export-manifest.json`），并在清单里列明原因。

**离线校验**（导入包和导出包都用同一个校验器，必须带严格 `--ledger-context`）：

```sh
python3 scripts/validate_photo_package.py path/to/photo-package.zip --ledger-context path/to/book-context.v1.json
```

可选本地复核：图文映射默认由你手工填写 3 列模板，或由本地模型读图后填写；如需人工核对“行号↔图片/顺序”，可使用本地 HTML/Markdown 复核页（不随包提供模板；规则以 [photo-workflow.md](photo-workflow.md) 与冻结规范 [photo-package-v1.md](photo-package-v1.md) 为准），确认后由脚本冻结 mapping 哈希；不让云端模型默认读取真实截图。

### 第 5 步：在 App 里导入或导出

- **导入**：在 R星记账的导入/导出页选择「导入带图片的账单包（ZIP）」。确认页会说明原图会保存到本机；如果你开启了云盘照片同步，原图会按现有设置上传，可在确认前跳转关闭。
- **补图**：如果之前已经导入过这份标准账单，再导入内含**字节完全相同**的账单文件的图文包，可以选择“给已有账单补图”，不会新增重复明细。若目标行已经有图片或图片记录损坏，会拒绝补图并显示：

  > 其中 N 行已有图片，M 行图片记录异常（无法读取图片记录），本包不能用于补图，可取消或作为新账单导入。

  补图成功后可在成功卡片或批次记录里撤销；撤销只移除本次补上的图片引用，未被其他记录引用的新图片文件会从 App 删除，撤销记录会保留供审计。
- **导出**：App 里新增「导出带图片的账单包（ZIP）」；它和本 Skill 的导出脚本使用同一套 `photo-package-v1`/`photo-package-v2` 格式（按账本内容决定 v1 或 v2，`format` 随账本版本），两边可互导。

> 导出包去向提醒：App 不会自动上传这个导出包；你选择保存到网盘或同步文件夹时，该位置可能按对应服务设置上传/备份。只想保留在本机请选本地文件夹。

## 合成示例先跑通

Skill 自带全部为合成数据的示例：

- 映射示例：[examples/photo-mapping-sample.csv](../examples/photo-mapping-sample.csv)
- 示例图片：`examples/photos-sample/`（极小 PNG/JPEG/WebP）
- 已生成好的示例包（解压包先运行 `scripts/materialize_examples.py --out examples` 物化后存在）：`examples/photo-package-sample.zip`

在 Skill 根目录执行（单行命令；PowerShell/CMD 用 `py -3` 与 `\` 路径）：

```sh
python3 scripts/validate_photo_package.py examples/photo-package-sample.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/build_photo_package.py --ledger examples/sample-ledger.csv --mapping examples/photo-mapping-sample.csv --photos-dir examples/photos-sample --out work/photo-import.zip --ledger-context examples/sample-ledger-context.json
```

`validate_photo_package.py` 精确输出 `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`；`build_photo_package.py` 精确输出 `{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}`（退出码均为 `0`）。更完整的首次使用步骤见 [onboarding.md](onboarding.md)，错误恢复见 [troubleshooting.md](troubleshooting.md)。

## 限额与常见问题

| 项目 | 上限 / 行为 |
|---|---|
| 单张图片 | ≤8 MiB；导出时超过只跳过并记 `photo_too_large`，不是整包失败 |
| 随包图片总数 | ≤2,000 张 |
| 解压后图片总字节 | ≤128 MiB（只算 `photos/**`） |
| ZIP 文件 | ≤64 MiB；条目 ≤2,500 |
| 导出三类跳过清单 | 合计 ≤5,000 条；`export-manifest.json` ≤1 MiB；超限报 `export_limit_exceeded`，不截断、不产半成品 |
| 空账单（0 行） | 不产包；脚本报「没有可转换的账目」，退出非 0 |
| 零图包 | `photos.csv` 仅表头；`photos/` 目录缺省或存在且为空都可以 |
| 压缩比 | 只限制 `photos/**` 图片：解压 >64 KiB 时压缩比不得超过 100:1；`ledger.xlsx` 的 XML 不受此限制 |
| 重名 | 导入制作时同一输出路径重名会直接拒绝，不自动改名、不加后缀 |
| 加密 / 符号链接 / 路径穿越 | 一律拒绝，没有“放宽校验”的选项 |

## AI 读图的边界

- 图片和账单行的对应关系默认由你手工填写 3 列模板，或让**本地模型**读图后填写。
- 若要让云端 AI 读图/整理，必须先得到图片主人的**明确同意**才上传；**禁止默认上传真实截图**。
- 本 Skill 的 Python 脚本本身零联网、零第三方依赖，只读输入、只写你指定的输出包。
- App 不提供 OCR 自动建账，也不允许 AI 替你猜缺失的账户、分类、金额或对应行。

## 相关文档

- 首次使用完整教程：[onboarding.md](onboarding.md)
- 排障：[troubleshooting.md](troubleshooting.md)
- 完整规范（导入 + 导出）：[photo-package-v1.md](photo-package-v1.md)（校验和见 `photo-package-v1.sha256`）、[photo-package-v2.md](photo-package-v2.md)（校验和见 `photo-package-v2.sha256`）
- 标准账单规范：[standard-ledger-v1.md](standard-ledger-v1.md)
- 脚本：`scripts/build_photo_package.py`、`scripts/export_photo_package.py`、`scripts/validate_photo_package.py`
