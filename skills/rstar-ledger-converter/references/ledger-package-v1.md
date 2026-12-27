# Rstar 统一标准账单包导入导出规范（ledger-package-v1）

- 规范版本：`ledger-package-v1`
- 状态：生效（随 Batch 0 落库，UTF-8 无 BOM + LF，校验和见同目录 `ledger-package-v1.sha256`）
- 上位依据：`ADR-0107`（统一账单导入导出包契约）、`ADR-0095`（`standard-ledger-v2` 与导出预检）、`ADR-0092`（图文包补图与安全限额）、`ADR-0096`（坏行跳过）、`ADR-0097`（`rstar-account-init-v1`）、`ADR-0098`（缺项确认建项）。
- 与既有冻结规范的关系：本规范是新增的统一容器格式，**不修改** 8 份既有冻结规范（`standard-ledger-v1/v2`、`photo-package-v1/v2` 及对应 `.sha256`）的任何字节。包内成员直接复用 `rstar-account-init-v1`、`standard-ledger-v1/v2` 与 `photos.csv`；旧版 App 不识别本格式时必须明确拒绝且零写入；新版 App 与转换 Skill 同时兼容历史 `photo-package-v1/v2`。
- 编码、行尾与校验和：正式落库文件固定为 **UTF-8 无 BOM + LF（`\n`）**；正式落库时同目录生成 `ledger-package-v1.sha256`（格式 `<64位小写hex>  ledger-package-v1.md`，见 §11），并原样镜像到转换 Skill 的 `references/` 目录。
- 隐私红线：示例、测试向量与夹具只允许使用合成数据；`manifest.json`、错误消息、校验报告与日志**严禁**出现真实备注、订单号、卡号、姓名、账户/分类/成员名称、本地绝对路径、损坏 `img_json` 原文或任何密钥。

## 1. 术语与约定

- **统一标准账单包（`ledger-package-v1`）**：以单个 ZIP 容器按需封装账户初始化清单（`accounts.csv`）、标准账单（`ledger.csv` 或 `ledger.xlsx`）与账单图片（`photos.csv` + `photos/**`），并由根目录 `manifest.json` 声明结构、统计与审计信息。
- **3 类可选固定顶层成员**：ZIP 根目录除必填 `manifest.json` 外的 3 类可选固定成员——`accounts.csv`、`ledger.csv` 或 `ledger.xlsx`（二选一）、`photos.csv`；其在 `manifest.json.contents` 中通过 5 个字段显式声明。
- **数据行号**：内嵌标准账单（`standard-ledger-v1/v2`）跳过版本标记行、表头行与完全空行后自 `1` 开始的业务数据行序号（CSV 与 XLSX 语义一致，v2 包含普通行与退款行，不因退款行重新编号）。`photos.csv` 与 `export_audit` 均使用该行号。
- **普通行**：v1 全部数据行，或 v2 第 19 列 `行角色` 为 `普通` 的数据行；仅普通行允许关联图片。
- **包级稳定错误码**：统一包使用前缀 `LEDGER_PKG_ERR:<code>`；历史 `photo-package-v1/v2` 兼容分支保持原有 `PHOTO_PKG_ERR:<code>`。稳定码仅用于诊断与程序分支，客户端必须映射为通俗本地化文案，严禁直接向用户展示技术错误码。

## 2. 包结构与顶层白名单

统一标准账单包（`ledger-package-v1`）ZIP 根目录直接存放以下成员，**禁止任何额外顶层文件/目录，禁止多套一层外层目录**：

```text
manifest.json                   # 必填：严格 JSON，format="rstar-ledger-package-v1"
accounts.csv                    # 可选固定成员 1：rstar-account-init-v1（与 ledger.* 至少存在其一）
ledger.csv | ledger.xlsx        # 可选固定成员 2：standard-ledger-v1/v2（导出固定写 ledger.csv）
photos.csv                      # 可选固定成员 3：存在任何 photos/** 文件时必填；零图时可省略，若放仅表头则须声明 contents.photos_manifest
photos/                         # 可选：JPEG/PNG/WebP 原图目录（零图时可省略或为空目录）
  r<数据行号>/<顺序>_<sha256>.<ext>   # 导出固定命名（如 photos/r1/1_<64hex>.png）
  <4位行号>/<原文件名>                # 导入制作包允许的安全子目录命名（如 photos/0001/receipt-1.jpg）
```

顶层约束：
1. `manifest.json` 必须存在且位于 ZIP 根目录。
2. `accounts.csv` 与 `ledger.{csv,xlsx}` **至少存在其一**；两者均缺失的合法 manifest 包在 §3 步骤 5 返回 `LEDGER_PKG_ERR:empty_package`。
3. `ledger.csv` 与 `ledger.xlsx` 不得同时存在，否则在 §3 步骤 3 返回 `LEDGER_PKG_ERR:multiple_ledgers`。
4. **`photos.csv` 与 `contents.photos_manifest` 单一规则**：
   - 只要 ZIP 根目录存在 `photos.csv` 文件（**含仅表头的零图 `photos.csv`**），或存在任意 `photos/**` **文件条目**，就必须在 `manifest.json.contents.photos_manifest` 声明 `"photos.csv"`（若存在 `photos/**` 文件但缺少 `photos.csv` 同样视为声明不成立）；
   - 无 `photos.csv` 且无任意 `photos/**` 文件条目的零图包必须**省略** `contents.photos_manifest`；
   - 空 `photos/` 目录条目本身不构成声明条件，与省略 `photos/` 目录按同一零图语义接受。
5. **顶层布局白名单（仅检查条目名称与安全路径，不按是否被 `photos.csv` 引用筛图）**：统一包 ZIP 根仅允许 `manifest.json`、`accounts.csv`、`ledger.csv` 或 `ledger.xlsx`、`photos.csv` 以及 `photos/` 目录树下的安全条目（允许空 `photos/` 目录与合法路径图片文件）。除上述之外的任何顶层文件或目录（包括 `__MACOSX/`、`.DS_Store`、`Thumbs.db`、`export-manifest.json`、外层套壳目录等）一律在 §3 步骤 3 返回 `LEDGER_PKG_ERR:invalid_package_layout`。`photos/**` 中未被 `photos.csv` 引用的多余图片留待步骤 6 返回 `LEDGER_PKG_ERR:orphan_photo`。
6. 仅当 ZIP 命中 §3 的**历史 `photo-package-v1/v2` 分支**时，顶层白名单单独允许可选的 `export-manifest.json`。

## 3. 版本识别、历史兼容与唯一 6 步校验顺序

解析 ZIP 文件时**必须严格按以下 6 步顺序判定**，同一无效输入只产生唯一确定错误码：

| 顺序 | 校验条件 | 唯一结果 / 稳定错误码 |
|---:|---|---|
| 1 | ZIP 容器损坏 / 加密 / 超过 64 MiB 或 2,500 条目 / 路径穿越或符号链接 / 重复或大小写冲突路径 | 依次返回 `LEDGER_PKG_ERR:` `invalid_zip` → `encrypted_zip` → `package_too_large` / `too_many_entries` → `unsafe_path` → `duplicate_entry` |
| 2 | 存在 `manifest.json`：解析严格 JSON 与 `format` 字段 | 非法 JSON 或未知 `format` → 固定 `LEDGER_PKG_ERR:invalid_manifest`；`format` 以 `"rstar-ledger-package-"` 开头且非 v1 → 固定 `LEDGER_PKG_ERR:package_version_unsupported`；`format == "rstar-ledger-package-v1"` → 进入步骤 3 |
| 2b | 无 `manifest.json`，但含 `ledger.csv` 或 `ledger.xlsx`（恰一个）且含 `photos.csv`（可选 `export-manifest.json`） | 识别为历史 `photo-package-v1/v2`：**保持原严格校验与补图语义（内部 `compat_mode=false`，不启用 §5.2 L3 容错）**，错误码保留 `PHOTO_PKG_ERR:<原码>` |
| 2c | 无 `manifest.json` 且不满足 2b 的任意其他 ZIP | 固定返回 `LEDGER_PKG_ERR:missing_manifest`，零写入 |
| 3 | 统一包顶层布局/白名单（仅查名称与安全路径，允许空 `photos/` 目录与 `photos/**` 安全条目） | 任意未允许顶层项 → 固定 `LEDGER_PKG_ERR:invalid_package_layout`；同时存在 `ledger.csv` 与 `ledger.xlsx` → 固定 `LEDGER_PKG_ERR:multiple_ledgers` |
| 4 | `manifest.json.contents` / `stats` / `export_audit` / `conversion` 一致性检查 | 声明与实际根固定成员不匹配、存在 `photos.csv`（含仅表头）或任意 `photos/**` 文件却未声明 `photos_manifest`、声明 `photos_manifest` 却缺 `photos.csv`、或无 `ledger.*` 却含 `photos.csv` 图片映射 → 固定 `LEDGER_PKG_ERR:invalid_manifest`（**先于步骤 5**） |
| 5 | 非空检查：`accounts_file` 与 `ledger_file` 均未声明，或 `account_rows + ledger_rows == 0` | 固定返回 `LEDGER_PKG_ERR:empty_package`，零写入 |
| 6 | 成员内容解析与 `photos.csv` ↔ `photos/**` 一一对账 | 解析 `accounts.csv`、`ledger.*`、`photos.csv`（`LEDGER_PKG_ERR:invalid_photos_header` / `invalid_photos_row`）→ 行号/普通行/顺序/重复映射 → 核对文件与目录（缺图固定 `missing_photo`，`photos/**` 未引用多余图固定 `orphan_photo`）→ 压缩比/单图大小/扩展名魔数/SHA-256 |

## 4. `manifest.json` Schema（严格 JSON）

### 4.1 语法与体积底线

- 编码：UTF-8（禁非法字节序列），最终字节数 **≤ 1 MiB（1,048,576 字节）**。
- **严格 JSON**：拒绝重复键、`NaN`、`Infinity`、非法转义、尾随内容、未知顶层字段与未知子对象字段；任何违反均返回 `LEDGER_PKG_ERR:invalid_manifest`。

### 4.2 字段定义

导出包（`kind = "export"`）固定包含 `export_audit`（顶层 5 字段、每个跳过项固定 7 字段）且**固定省略 `conversion`**：

```json
{
  "format": "rstar-ledger-package-v1",
  "kind": "export",
  "created_at_ms": 1766800000000,
  "contents": {
    "accounts_file": "accounts.csv",
    "accounts_format": "rstar-account-init-v1",
    "ledger_file": "ledger.csv",
    "ledger_format": "standard-ledger-v2",
    "photos_manifest": "photos.csv"
  },
  "stats": {
    "account_rows": 4,
    "ledger_rows": 25,
    "photos_included": 2,
    "photo_bytes": 16384
  },
  "export_audit": {
    "missing_count": 0,
    "unsupported_count": 0,
    "missing_photos": [],
    "unsupported_photos": [],
    "invalid_refs": []
  }
}
```

导入制作包（如转换 Skill 生成，`kind = "import"`）固定省略 `export_audit`，可附 `conversion` 审计段：

```json
{
  "format": "rstar-ledger-package-v1",
  "kind": "import",
  "created_at_ms": 1766800000000,
  "contents": {
    "accounts_file": "accounts.csv",
    "accounts_format": "rstar-account-init-v1",
    "ledger_file": "ledger.csv",
    "ledger_format": "standard-ledger-v1"
  },
  "stats": {
    "account_rows": 3,
    "ledger_rows": 18,
    "photos_included": 0,
    "photo_bytes": 0
  },
  "conversion": {
    "tool_version": "2.0.0",
    "source_kind": "generic_csv",
    "source_file_sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    "missing_fields_declared": ["category", "account_opening"],
    "inferred_count": 0,
    "excluded_rows_count": 2
  }
}
```

| 字段路径 | 类型 | 必填条件 | 约束与语义 |
|---|---|---|---|
| `format` | `string` | 必填 | 固定 `"rstar-ledger-package-v1"` |
| `kind` | `string` | 必填 | 固定枚举 `"export"` 或 `"import"` |
| `created_at_ms` | `i64` | 必填 | 包创建 UTC 毫秒时间戳（`>= 0`） |
| `contents` | `object` | 必填 | 声明 3 类可选固定成员对应的 5 个字段；必须与 ZIP 根目录实际固定成员 100% 一致（声明有但 ZIP 缺，或 ZIP 有但未声明，均固定报 `invalid_manifest`）。`photos/**` 文件由 `photos.csv` 在步骤 6 一一对账，不逐条列于此 |
| `contents.accounts_file` | `string` | 存在 `accounts.csv` 时必填 | 固定 `"accounts.csv"`；与 `accounts_format` 成对出现，无账户成员时省略 |
| `contents.accounts_format` | `string` | 存在 `accounts.csv` 时必填 | 固定 `"rstar-account-init-v1"` |
| `contents.ledger_file` | `string` | 存在 `ledger.*` 时必填 | 固定 `"ledger.csv"` 或 `"ledger.xlsx"`；`kind=="export"` 时固定 `"ledger.csv"`；与 `ledger_format` 成对出现，无账单成员时省略 |
| `contents.ledger_format` | `string` | 存在 `ledger.*` 时必填 | 固定 `"standard-ledger-v1"` 或 `"standard-ledger-v2"`，必须与内嵌账单版本标记一致 |
| `contents.photos_manifest` | `string` | 存在 `photos.csv`（含仅表头）或任意 `photos/**` 文件条目时必填 | 固定 `"photos.csv"`；无 `photos.csv` 且无任意 `photos/**` 文件条目的零图包省略（空 `photos/` 目录条目本身不构成声明条件） |
| `stats.account_rows` | `i64` | 必填 | `accounts.csv` 非空数据行数（无账户成员为 `0`），必须等于实际解析行数 |
| `stats.ledger_rows` | `i64` | 必填 | `ledger.*` 业务数据行数（无账单成员为 `0`），必须等于实际解析行数；`account_rows + ledger_rows >= 1` |
| `stats.photos_included` | `i64` | 必填 | 实际随包并列于 `photos.csv` 的图片条目数（无图为 `0`） |
| `stats.photo_bytes` | `i64` | 必填 | 写入 ZIP 的全部 `photos/**` 条目原始字节总和（同一图片被多行引用时按各条目分别计入；对应导出 DTO 的 `included_photo_bytes`） |
| `export_audit` | `object` | `kind=="export"` 必填；`kind=="import"` 禁填 | 顶层 5 字段：`missing_count`, `unsupported_count`, `missing_photos[]`, `unsupported_photos[]`, `invalid_refs[]`；每个跳过项固定 7 字段（沿用 `photo-package-v2` §7）；`key` 仅合法相对键，损坏项固定 `""`；合计 `<= 5,000` |
| `conversion` | `object` | `kind=="export"` **固定省略**；`kind=="import"` 可选 | 脱敏转换审计：`tool_version`（非空短串，由工具 `VERSION` 派生）、`source_kind`（非空短标识）、`source_file_sha256`（64 位小写 hex）、`missing_fields_declared`（真实缺失字段枚举，≤32 项，不得漏报或虚报）、`inferred_count`（`>=0`，**仅统计经用户确认规则执行的确定性归一条数，绝不表示编造/猜测缺失事实**）、`excluded_rows_count`（`>=0`）。制作工具严禁伪造期初余额、信用额度、分类或时间 |

## 5. 包内成员规范

### 5.1 账户成员（`accounts.csv`）

1. **格式**：复用 `rstar-account-init-v1`（UTF-8 容忍 BOM、RFC 4180、首行 `#rstar-account-init-v1`、次行精确 9 列 `名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产`、非空数据行 `<= 2,000`）。
2. **缺类型容错（仅统一包 `manifest.kind == "import"`，内部 `compat_mode = true`）**：当 `manifest.kind == "import"` 且某行 `类型` 列为空时，不整包拒绝，而是进入预检待补选列表，要求用户在确认页逐条指定 `0..7` 有效账户类型；未全部指定前禁止提交（`LEDGER_PKG_ERR:account_kind_unresolved`），绝不静默猜测。统一包 `manifest.kind == "export"` 与独立 `account_init_*` 接口固定内部 `compat_mode = false`，空类型严格拒绝 `account_type_invalid`。
3. **联合预检与单事务应用**：
   - 独立调用 `account_init_*` 接口仍保持顺序流程语义；
   - 作为 `ledger-package-v1` 成员时，预检将 `accounts.csv` 即将新建的账户注入虚拟账户查找表，使内嵌 `ledger.*` 引用这些新账户时不误报缺账户；
   - 提交时在统一包**同一写门短事务**内先应用 `accounts.csv`（新建写入期初余额；已有同名存活账户默认保持不动不叠期初，仅用户显式点名时更新非期初属性），再写入账单流水与图片；任一步失败整事务回滚。
4. **仅账户包与批次撤销语义**：
   - 仅含 `accounts.csv`（无 `ledger.*`）的包提交时不写 `import_batches` 与账单指纹、不生成批次撤销入口，由账户管理页维护；
   - 含 `ledger.*` 的统一包撤销批次时，仅软删该批次流水与挂接图片并重算账户余额；**随统一包新建的账户予以保留（不自动删除）**。

### 5.2 账单成员（`ledger.csv` / `ledger.xlsx`）

1. **格式**：复用 `standard-ledger-v1`（18 列）或 `standard-ledger-v2`（首行 `#rstar-standard-ledger-v2` + 29 列），数据行 `<= 50,000`；XLSX 单 XML ≤16 MiB、累计 XML ≤48 MiB、文件 ≤64 MiB、条目 ≤256、拒绝 DTD/外部实体。`contents.ledger_format` 必须与实际版本标记严格匹配；未知 `#rstar-standard-ledger-*` 标记返回 `CSV_ERR:standard_ledger_version_unsupported` / `XLSX_ERR:standard_ledger_version_unsupported`。
2. **缺字段容错与严格模式唯一边界（不新增公共参数）**：
   - **成员与可空列**：缺 `小类`、`备注`、`报销`、`不计收支/预算`、`收付状态`、`借贷对方`、`优惠`、`手续费`、`币种`、`图标` 等标准可空列均按原标准空语义处理。
   - **统一包 `manifest.kind == "import"`（内部固定 `compat_mode = true`）**：
     - 非转账行缺 `大类` / 缺 `账户` 不整包失败，按 `(kind, detail_type)` 归入「缺项待确认」区；用户必须选择映射到已有项、新建项或跳过（含所属 v2 引用组整组跳过）。**严禁向账本数据库写入 `group_id = NULL` 或 `account_id = NULL`**；未决断提交返回 `LEDGER_PKG_ERR:blank_field_unresolved`。
     - 仅含 `YYYY-MM-DD` 的有效日期按本地当日 `00:00:00` 解析并计数显式告知，绝不静默伪造随机时间。
     - 缺类型/缺金额/非法日期/转账缺对方账户/v2 组内错误归入可确认跳过行（上限 200 行，v2 引用组须整组闭合），不整包失败。
   - **统一包 `manifest.kind == "export"`（内部固定 `compat_mode = false`）**：导入与导出均必须严格满足 `standard-ledger-v1/v2`（缺大类/缺账户/仅日期分别严格报 `group_required`/`account_required`/`date_invalid`，不得靠容错回导）。
   - **独立 `import_csv`/`import_xlsx`/`import_preflight`/`account_init_*` 与历史 `photo-package-v1/v2`（内部固定 `compat_mode = false`）**：保持 100% 原严格行为与旧错误码。

### 5.3 图片清单与目录（`photos.csv` 与 `photos/**`）

1. **`photos.csv`**：UTF-8（容忍 BOM）、RFC 4180、精确 4 列 `数据行号,图片顺序,图片路径,SHA256`（列结构与路径规则沿用 `photo-package-v2` §4；统一包下表头/行语法错误固定返回 `LEDGER_PKG_ERR:invalid_photos_header` / `LEDGER_PKG_ERR:invalid_photos_row`）。
   - `数据行号` 必须落在 `1..stats.ledger_rows`，且必须指向**普通行**；指向 v2 `退款子单` 或 `退款差额` 行整包拒绝 `LEDGER_PKG_ERR:photo_row_not_allowed`。包内无 `ledger.*` 却含图片映射已在 §3 步骤 4 拒绝 `LEDGER_PKG_ERR:invalid_manifest`。
   - `图片顺序` 同行内自 `1` 连续递增且 `(数据行号, 图片顺序)` 唯一；导出按实际随包图重编 `1..M`。
   - `图片路径` 必须以 `photos/` 开头、相对 ZIP 根、无 `\`/绝对路径/盘符/`.`/`..`/空段/控制字符、长度 ≤200 字符、层级 ≤6、且全局唯一不重复引用。
   - `SHA256` 为 64 位小写 hex，必须与对应图片原始字节 SHA-256 完全一致（不符报 `LEDGER_PKG_ERR:hash_mismatch`）。
2. **`photos/**` 格式与安全**：
   - 仅允许 JPEG（`.jpg`/`.jpeg`，魔数 `FF D8 FF`）、PNG（`.png`，魔数 `89 50 4E 47 0D 0A 1A 0A`）、WebP（`.webp`，魔数 `RIFF....WEBP`），扩展名与魔数必须同时匹配；GIF、HEIC/HEIF 及伪装文件一律拒绝 `LEDGER_PKG_ERR:unsupported_photo_format`。
   - §3 步骤 6 对 `photos/**` 中所有文件与 `photos.csv` 做一一对应校验：缺文件固定报 `LEDGER_PKG_ERR:missing_photo`，未被引用多余文件固定报 `LEDGER_PKG_ERR:orphan_photo`。

## 6. 安全底线与硬限额

| 限额项 | 上限 | 超限行为 |
|---|---|---|
| ZIP 文件体积 | ≤ 64 MiB（67,108,864 B） | 导入 `package_too_large` / 导出 `export_limit_exceeded` |
| ZIP 总条目数（含目录条目） | ≤ 2,500 | 导入 `too_many_entries` / 导出 `export_limit_exceeded` |
| 单张图片原始字节 | ≤ 8 MiB（8,388,608 B） | 导入 `photo_too_large`；导出**单张跳过**记 `photo_too_large` |
| 随包图片总数 | ≤ 2,000 张 | 导入 `too_many_photos` / 导出 `export_limit_exceeded` |
| `photos/**` 解压后总字节 | ≤ 128 MiB（134,217,728 B） | 导入 `package_too_large` / 导出 `export_limit_exceeded` |
| `photos/**` 压缩比（>64 KiB 条目） | `uncompressed / compressed <= 100` | 导入 `compression_ratio`（不约束 CSV/XLSX/JSON） |
| `manifest.json` 严格 JSON 字节 | ≤ 1 MiB（1,048,576 B） | 导入 `invalid_manifest` / 导出 `export_limit_exceeded` |
| `photos.csv` 字节 | ≤ 8 MiB（8,388,608 B） | 导入 `file_too_large` / 导出 `export_limit_exceeded` |
| `ledger.*` 数据行数 | ≤ 50,000 行 | 导入 `CSV_ERR/XLSX_ERR:too_many_rows` / 导出 `export_limit_exceeded` |
| `accounts.csv` 数据行数 | ≤ 2,000 行 | 导入 `CSV_ERR:too_many_rows` / 导出 `export_limit_exceeded` |
| `export_audit` 三类跳过合计 | ≤ 5,000 条 | 导入 `invalid_manifest` / 导出 `export_limit_exceeded` |
| 磁盘可用空间预留 | 导入 `total_photo_uncompressed_bytes + 40 MiB`；导出 `accounts_csv_bytes + ledger_csv_bytes + included_photo_bytes + manifest_bytes + 8 MiB`（`included_photo_bytes` 对应 `manifest.stats.photo_bytes`） | `insufficient_space`（零写入） |

ZIP 安全底线（不可放宽）：拒绝损坏 ZIP（`invalid_zip`）、加密/口令 ZIP（`encrypted_zip`）、符号链接条目（`unsafe_path`）、重复或大小写冲突路径（`duplicate_entry`）、目录与文件同名冲突、条目声明大小与实际解压字节不符。

## 7. 导出契约

1. **只读与预检阻断顺序（`probe` 与 `begin` 均强制执行，零文件）**：
   - ① 检查账本存在且未删（否则 `LEDGER_PKG_ERR:book_not_found`）；
   - ② 运行既有 `export_preflight`（五类 blocking 原样阻断 `EXPORT_ERR:<code>`）；
   - ③ 检查业务数据行数 `<= 50,000` 且存活账户数 `<= 2,000`（任一超限返回 `LEDGER_PKG_ERR:export_limit_exceeded`）；
   - ④ 检查存活账户：存在非账本主币存活账户阻断裸码 `account_export_foreign_currency`，存在同名存活账户阻断裸码 `account_export_duplicate_name`；
   - ⑤ 0 存活账户且 0 业务流水返回 `LEDGER_PKG_ERR:empty_package`。
2. **账户成员与账单成员**：有存活账户时固定写出 `accounts.csv`（`rstar-account-init-v1`）；有业务流水时按 `time_ms ASC, id ASC` 写出 `ledger.csv`（自动判定 `standard-ledger-v1` 或 `standard-ledger-v2`）。仅有存活账户而 0 流水时，导出仅含 `manifest.json` + `accounts.csv` 的合法包（`ledger_rows = 0`）。
3. **三类图片跳过**：仅扫描普通行 `img_json`；缺图（`missing_file`）、不可打包（`unsupported_format`/`photo_too_large`/`read_error`）、损坏引用（`invalid_img_json`，`key=""`）分别记入 `manifest.json.export_audit`，跳过不致整包失败；实际随包图每行重编 `1..M`。
4. **确定性 ZIP 与原子落盘**：固定条目顺序（`manifest.json` → 可选 `accounts.csv` → 可选 `ledger.csv` → 可选 `photos.csv` → 按路径升序的 `photos/**`）、固定时间戳/权限（图片 Stored，文本 Deflated）、`conversion` 固定省略；同快照 + 同 `exported_at_ms` 两次导出字节一致。先锁外流式写 `<tmp>.part` → flush/sync → 原子 `rename`；失败/取消/panic 清理 `.part`。客户端经 SAF 另存到用户选定位置后清理临时文件。

## 8. 导入、重复指纹、补图与回滚语义

1. **TOCTOU 绑定**：预检计算整个 ZIP 文件的 `source_sha256`；提交进入写门后首先重算 ZIP `source_sha256`，不符即拒绝 `LEDGER_PKG_ERR:preflight_stale`、零写入。
2. **重复指纹**：含 `ledger.*` 时以当前账本 `book_id` + 内嵌 `ledger.*` 原始字节 SHA-256 判定重复（不含 `accounts.csv`/`photos`/`manifest.json`）；默认拦截重复，用户显式确认 `allow_duplicate=true` 时作为新批次导入。仅账户包不写账单指纹。
3. **补图模式（`SupplementExisting`）**：当包内包含 `ledger.*` 与 `photos.csv` 且命中同账本活跃完整批次时，用户可选择仅为既有批次补充图片；补图模式下**显式忽略 `accounts.csv`**（零账户写入），且 `begin` 在写门内重查目标批次并校验完整性与冲突，审计与撤销完全沿用 `photo-package-v2` §9.2。
4. **全事务回滚**：锁外完成图片校验与 staging 后，在单次写门短事务中依次应用账户、缺项映射、流水与图片落位；任一步失败整事务 `ROLLBACK` 并删除本次新落位照片文件与 staging 目录，数据库与照片目录保持提交前一致。

## 9. 稳定错误码全表（`LEDGER_PKG_ERR:<code>`）

- **容器与清单**：`invalid_zip`、`encrypted_zip`、`unsafe_path`、`duplicate_entry`、`file_too_large`、`too_many_entries`、`package_too_large`、`compression_ratio`、`missing_manifest`、`invalid_manifest`、`invalid_package_layout`、`package_version_unsupported`、`empty_package`、`multiple_ledgers`
- **图片与照片代**：`invalid_photos_header`、`invalid_photos_row`、`row_out_of_range`、`invalid_order`、`duplicate_mapping`、`missing_photo`、`orphan_photo`、`hash_mismatch`、`unsupported_photo_format`、`too_many_photos`、`photo_too_large`、`photo_row_not_allowed`、`invalid_current_generation`、`current_generation_changed`、`photo_storage_error`
- **预检与计划**：`preflight_stale`、`account_kind_unresolved`、`blank_field_unresolved`、`missing_item_unresolved`、`missing_item_choice_invalid`、`missing_item_ambiguous`、`create_name_duplicate`、`missing_item_conflict`、`category_parent_unresolved`、`too_many_missing_items`、`skip_selection_invalid`、`skip_line_not_invalid`、`skip_group_incomplete`、`too_many_invalid_rows`、`no_valid_rows`
- **补图、会话与导出**：`supplement_batch_not_found`、`supplement_batch_modified`、`supplement_target_has_photos`、`insufficient_space`、`canceled`、`no_current_book`、`book_not_found`、`import_busy`、`export_busy`、`session_not_found`、`export_limit_exceeded`、`exported_at_mismatch`、`export_write_error`、`internal_error`

> 历史 `photo-package-v1/v2` 兼容分支保持原有 `PHOTO_PKG_ERR:<原码>`；导出预检透传 `EXPORT_ERR:<code>` 及裸码 `account_export_duplicate_name`/`account_export_foreign_currency`。

## 10. 合成示例与负例矩阵

所有测试向量均使用合成数据（如 `示例账户A`、`餐饮`、`synthetic-receipt-1.png`）：

| 编号 | 用例场景 | 期望结果 |
|---|---|---|
| **P1** | 完整导出包（`manifest.json` + `accounts.csv` + `ledger.csv(v2)` + `photos.csv` + `photos/r1/1_<sha>.png`） | 预检通过、单事务入库、余额与图片对账一致；再次导出**业务内容（账户、流水、图片映射）无损往返一致**（同快照+同 `exported_at_ms` 时逐字节一致） |
| **P2** | 仅账户包（`manifest.json` + `accounts.csv`，`ledger_rows=0`） | 合法通过，不建批次、不写指纹，新建账户写期初、已有账户默认保持不变 |
| **P3a** | 零图包（无 `photos.csv`、无 `photos/**` 文件、省略 `contents.photos_manifest`；可省略或含空 `photos/` 目录） | 合法通过，按零图语义导入 |
| **P3b** | 零图包（含仅表头 `photos.csv` 且在 `contents.photos_manifest` 声明 `"photos.csv"`，无 `photos/**` 文件） | 合法通过，与 P3a 按同一零图语义导入 |
| **P4** | 跨 App 缺字段导入包（`kind="import"`，非转账行缺大类/缺账户、仅日期 `YYYY-MM-DD`、账户缺类型，附 `conversion`） | 内部 `compat_mode=true` 预检不整包失败，用户补选映射或跳过后入库且零 NULL；同数据改 `kind="export"` 或走独立 CSV/account_init 均严格拒绝 |
| **P5** | 历史 `photo-package-v1/v2` ZIP（无 `manifest.json`，含 `ledger.{csv,xlsx}` 恰一个 + `photos.csv` + 可选 `export-manifest.json`） | 自动识别兼容（原严格校验），支持新导入与同指纹补图，错误保留 `PHOTO_PKG_ERR:*` |
| **N1** | 未知未来版本（`manifest.json.format = "rstar-ledger-package-v2"`） | 固定拒绝 `LEDGER_PKG_ERR:package_version_unsupported`，零写入 |
| **N2** | ZIP 根目录夹带未允许顶层文件（如 `extra.txt`、`__MACOSX/` 或 `export-manifest.json`） | 步骤 3 固定拒绝 `LEDGER_PKG_ERR:invalid_package_layout`，零写入 |
| **N3** | 含 `manifest.json` 但声明与实际固定成员不符（含：存在仅表头 `photos.csv` 或 `photos/**` 文件却未声明 `photos_manifest`、声明 `photos_manifest` 却缺 `photos.csv`、无 `ledger.*` 却含 `photos.csv` 映射） | 步骤 4 固定拒绝 `LEDGER_PKG_ERR:invalid_manifest`，零写入 |
| **N4** | 合法 `manifest.json` + `photos.csv`，但 `photos/**` 含未被引用孤儿图，或缺少被引用图片 | 步骤 6 分别固定拒绝 `LEDGER_PKG_ERR:orphan_photo` / `LEDGER_PKG_ERR:missing_photo`，零写入 |
| **N5** | 加密 ZIP / 路径穿越 `../` / 符号链接 / 压缩比 >100:1 / 假扩展名魔数 / SHA-256 篡改 | 对应安全错误码硬拒绝，零写入 |
| **N6** | `photos.csv` 指向 v2 `退款子单` 行 | 拒绝 `LEDGER_PKG_ERR:photo_row_not_allowed`，零写入 |
| **N7** | 0 账户且 0 流水（导入或导出） | 步骤 5 固定拒绝 `LEDGER_PKG_ERR:empty_package`，不产空包 |
| **N8** | 导出账本含非主币/同名存活账户、超过 50,000 行流水或超过 2,000 个存活账户（2,001） | 分别阻断 `account_export_foreign_currency` / `account_export_duplicate_name` / `LEDGER_PKG_ERR:export_limit_exceeded`，零文件 |
| **N9** | 预检后篡改原 ZIP 文件再提交 | 拒绝 `LEDGER_PKG_ERR:preflight_stale`，零写入 |
| **N10** | Skill 防改账负例：未确认 `ledger-package.mapping.draft.json` 即生成 / 非交互或 `--yes` 调用 `confirm-package` / 手改产物任意类型金额差 1 分 / 静默删行 / 伪造期初或信用额度或分类 / 篡改包内成员或回执 SHA | `confirm-package`/`build_ledger_package.py`/`verify-package` 分别拒绝 `mapping_unconfirmed` / `non_interactive_rejected`（退出 `2`）/ `artifact_amount_mismatch` / `artifact_row_count_mismatch` / `fabricated_field_rejected` / `artifact_mismatch` |

## 11. 校验和文件与镜像规程

本规范随 **Batch 0** 落库到 `docs/import/ledger-package-v1.md`（UTF-8 无 BOM + LF），并按以下步骤生成同目录校验和文件、镜像到转换 Skill：

```bash
sha256sum docs/import/ledger-package-v1.md | sed 's|docs/import/||' > docs/import/ledger-package-v1.sha256
cp docs/import/ledger-package-v1.md skills/rstar-ledger-converter/references/ledger-package-v1.md
cp docs/import/ledger-package-v1.sha256 skills/rstar-ledger-converter/references/ledger-package-v1.sha256
```

校验和文件格式固定为单行 `<64位小写hex>  ledger-package-v1.md`（两个空格 + 文件名 + LF）。**Batch 0** 生成并镜像上述 `.sha256` 文件，**Batch 4** 在同步转换 Skill 时将其纳入 `scripts/check-import-skill.sh` 的字节一致校验（`:95-112`）与包内 `references` 清单（`:542-611`），同时保持 8 份旧冻结规范 SHA 零变动。
