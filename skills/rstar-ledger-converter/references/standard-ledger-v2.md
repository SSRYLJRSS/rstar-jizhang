# Rstar 标准单表账单导入导出规范（v2）

- 规范版本：`standard-ledger-v2`
- 批准日期：2026-12-22
- 上位依据：ADR-0095（标准账本 v2 与导出前预检，见 `docs/adr/ADR-0095-standard-ledger-v2-and-export-preflight.md`）、ADR-0088（18 列标准单表 v1）、ADR-0077（多币种与历史外币快照）、ADR-0027（本地时间与 UTC 毫秒）、ADR-0086（退款父子关系）
- 关系：[standard-ledger-v1.md](standard-ledger-v1.md) 保持冻结、字节不改；v2 是新版本号，不原地扩列。v1 版 Skill 与旧版 App 不识别 v2，遇到 v2 明确拒绝。新版 App 与新版转换 Skill 同时读 v1 与 v2，默认导出仍为 v1，只有账本含 v1 无法无损表达的内容时整文件导出 v2。
- 行尾与校验：本文件固定为 **UTF-8 无 BOM + LF（`\n`）**；同目录 `standard-ledger-v2.sha256` 保存原始字节的 SHA-256 校验和（格式 `<64位小写hex>  standard-ledger-v2.md`），严禁 CRLF 转换或手改校验和。
- 隐私：本规范中的示例、向量与夹具只用合成数据；错误、报告、收据与导出预检结果不得回显真实备注、订单号、姓名、账户/分类/成员名、路径或原始行文本。

## 1. 容器、版本标记与识别

v2 与 v1 一样支持 CSV 与 XLSX 两种同构容器，表头、列序、值域与校验语义 100% 一致。

1. **标准 CSV**：UTF-8（导入容忍开头 UTF-8 BOM，也沿用 Skill 对 GB18030/GBK 源文件的严格解码口径；非法字节不替换）；行尾支持 LF 或 CRLF；逗号分隔；字段含逗号、双引号或换行时按 RFC 4180 使用英文双引号包裹并以 `""` 转义。完全空记录跳过。沿用 v1 安全限额：文件 ≤64 MiB、数据行 ≤50,000、单字段 ≤1 MiB、单条原始记录 ≤4 MiB、单条记录 ≤256 列、NUL 拒绝。
2. **标准 XLSX**：优先读取工作表 `账单`，无 `账单` 时读取首个工作表（若为旧 6 表结构则按旧格式拒绝）；字符串单元格支持 `inlineStr`、`sharedStrings` 与 `str`；数字单元格不得用浮点转换；沿用单 XML ≤16 MiB、累计 XML ≤48 MiB、ZIP ≤64 MiB、条目 ≤256、工作表数据行 ≤50,000、拒绝 `<!DOCTYPE`/`<!ENTITY`、路径穿越、符号链接、加密条目、公式 `<f>` 与外部链接等安全边界。
3. **首条非空记录为版本标记**：v2 文件第一条非空记录必须是**单格** `#rstar-standard-ledger-v2`（CSV 是一条仅有一个字段的记录；XLSX 是一行仅一个非空单元格）；下一条非空记录必须是精确 **29 列**表头；数据从再下一条开始（CSV 为第 3 条非空记录起，XLSX 为第 3 行起）。不允许前置说明段。
4. **统一版本识别**（新版 App 与新版 Skill 一致）：
   - 首条非空记录精确等于 v1 的 18 列表头 → 按 `standard-ledger-v1` 解析；
   - 首条非空记录精确等于单格 `#rstar-standard-ledger-v2` → 按 v2 解析；标记后的下一条非空记录（表头）必须精确等于 29 列表头，否则 `invalid_header`（App 侧为 `CSV_ERR:invalid_header` / `XLSX_ERR:invalid_header`）；
   - 首条非空记录以 `#rstar-standard-ledger-` 开头、但不是 v2 标记（例如 `#rstar-standard-ledger-v3`） → 稳定错误码 `standard_ledger_version_unsupported`（App 侧为 `CSV_ERR:standard_ledger_version_unsupported` / `XLSX_ERR:standard_ledger_version_unsupported`），UI 短句「此文件需新版 Rstar」。不得按 v1/v2 猜测或部分读取；
   - 其它内容仍为 `invalid_header`。
5. **旧版拒绝**：旧版 App 读 v2 时首条记录只有一格，按既有逻辑返回 `CSV_ERR:invalid_header` / `XLSX_ERR:invalid_header`（提示可能是旧导出转换提示，已知且不写入任何数据）；旧版 Skill 与 `photo-package-v1` 校验器同样稳定失败，不静默错导。新版读 v1 与 v2；未知更新版本一律 `standard_ledger_version_unsupported`。
6. **photo-package 关系**：`photo-package-v1` 冻结为只接受 18 列 v1 `ledger.csv/xlsx`，遇到 v2 ledger 或新版本字段必须明确拒绝；`photo-package-v2` 由后续卡另立新规范，不改写 v1。未提供 photo-package-v2 时，带 v2 触发内容的图片导出必须由预检 blocking `export_photo_package_v2_required` 拒绝，不能静默降级。

## 2. 精确 29 列表头

第 1–18 列名称、顺序和基本值域沿用 v1，第 19–29 列为 v2 新增（`是否报销` 固定在第 29 列，不移动既有列）。v2 标记后的表头必须逐字、逐序精确匹配下列 29 列；缺列、多列、改名、错序均 `invalid_header`：

```text
类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000,行角色,行键,父行键,组合组键,组合组名,借贷方向,对方金额,到期还款日,手续费含金额,导入键,是否报销
```

### 2.1 第 1–18 列

第 1–18 列完全沿用 v1（详见 [standard-ledger-v1.md](standard-ledger-v1.md) 第 3 节），并按“行角色”约束：普通行与 v1 相同；`退款子单`/`退款差额` 行的 `金额` 符号与允许留空的列见 §3。v2 第 8 列 `报销`（`bx_state`）对 `转账`/`借贷` 普通行仍恒留空（v1 兼容规则），历史残留 `bx_state` 不写入 v2，重导后归一为 0；`是否报销` 由第 29 列原样保留（§2.2）。

### 2.2 第 19–29 列逐列定义

| 列序 | 列名 | 必填 | 类型与精确值域 | 规则与稳定错误码 |
|---:|---|---|---|---|
| 19 | `行角色` | 是 | `普通` / `退款子单` / `退款差额`；空或其他非法 | 空视为非法；任何非枚举值报 `v2_row_role_invalid`（列 `行角色`）。旧版/非法角色整行按结构错误处理。 |
| 20 | `行键` | 是 | `^h2:[0-9a-f]{64}$`（ASCII，≤128 字符），文件内唯一 | 缺失或格式非法报 `v2_row_key_invalid`；同文件内第二次及以后重复报 `v2_row_key_duplicate`（列 `行键`）。不透明标记，不得含原始订单号/备注/姓名，不展示、不落库为业务字段。生成算法见 §3.1。 |
| 21 | `父行键` | 退款行必填 | `普通` 行必须为空；`退款子单`/`退款差额` 必填且引用同文件唯一一条 `普通` 行，且该父单类型必须为 `支出`/`收入` | 普通行非空、退款行缺失/格式非法/悬空/父行不是普通行或父单类型非支出收入，均报 `v2_parent_key_invalid`。父行键与行 `类型` 不一致、或退款行类型不是支出/收入，报 `v2_refund_parent_mismatch`（列 `类型`）。 |
| 22 | `组合组键` | 否 | 空或 `^c2:[0-9a-f]{64}$`；仅 `普通` 行可填，且该普通行不得是退款父单 | 非法格式、非普通行填写、退款父单填写（退款组与组合组不得重叠，见 §3.6）均报 `v2_combo_invalid`（列 `组合组键`）。空表示不属组合。Skill 生成可用 `c2:` + SHA-256 确定性哈希。 |
| 23 | `组合组名` | 否 | 可选；无 `组合组键` 时必须为空；同一 `组合组键` 的非空组名必须一致；退款父单不得填写 | 无键有名称、同键多个不同非空名称、非普通行填写、退款父单填写均报 `v2_combo_invalid`（列 `组合组名`）。同一组内空名称与非空名称并存时按非空组名一致性校验。 |
| 24 | `借贷方向` | 否 | 仅 `借贷` 的 `普通` 行可填：`借入` / `收款` / `借出` / `还款`（映射 `borrow_in` / `collect` / `lend_out` / `repay`） | 其他类型或行角色非空、或值不在四枚举，报 `v2_loan_role_invalid`（列 `借贷方向`）。空 = 沿用 App 现有二级分类名推断；显式值写入 `details.loan_role`。 |
| 25 | `对方金额` | 否 | 仅 `转账`/`借贷` 的 `普通` 行可填；按账本主币小数位解析的非负定点十进制，`0 <= cents <= 10_000_000_000_000`（1e13，内部整数 x100 分）；禁负号、千分位、符号、科学计数法与非 ASCII 数字 | 其他类型或行角色非空报 `v2_target_amount_not_allowed`（列 `对方金额`）；允许行格式非法沿用 `amount_empty` / `amount_invalid` / `amount_invalid_decimals` / `amount_overflow` 等严格金额码。空 = 回退 `金额`（`target_amount_cents=None`）。 |
| 26 | `到期还款日` | 否 | 仅 `借贷` 的 `普通` 行可填；本地时间精确 `YYYY-MM-DD HH:MM:SS`（ASCII 数字，按调用方 `utc_offset_ms` 转 UTC 毫秒，规则同 v1 日期列与 ADR-0027） | 其他类型或行角色非空报 `v2_due_date_not_allowed`（列 `到期还款日`）；格式或日历时间非法报 `invalid_date`。空 = 无还款日。 |
| 27 | `手续费含金额` | 否 | `是` 或空；退款行必须留空 | 其他值或退款行非空报 `v2_fee_included_invalid`（列 `手续费含金额`）。`是` 写入 `details.fee_included=1`，空为 0。 |
| 28 | `导入键` | 否 | 空或 `^h1:[0-9a-f]{64}$`；不接受既有自动记账明文 `app_key:order_id` 或任何其它值 | 非空非法报 `v2_import_key_invalid`；同文件内重复非空导入键，第二次及以后报 `v2_import_key_duplicate`（列 `导入键`）。错误/报告不回显键值或订单号。生成与冲突规则见 §4。 |
| 29 | `是否报销` | 否 | 空 / `是` / `否`；仅 `普通` 行可填（`转账`/`借贷` 普通行也可填，用于保留历史 `is_reimburse`） | 普通行写回 `details.is_reimburse`：`是`=1、`否`=0、空按 `bx_state != 0` 兼容推导（等价旧导入按第 8 列 `报销` 推导；`转账`/`借贷` 第 8 列恒空故空值推导为 0）。非普通行非空或任何行取其它值报 `v2_is_reimburse_invalid`（列 `是否报销`）。 |

## 3. 行角色、退款、借贷、组合与报销口径

### 3.1 行键生成算法

- **App 导出固定算法**：`行键 = "h2:" + hex(SHA-256(UTF-8("rstar-ledger-v2-row\0" + book_id + ":" + detail_id)))`，小写 64 位 hex。
- **转换 Skill 生成算法**：`行键 = "h2:" + hex(SHA-256(UTF-8("rstar-ledger-v2-skill-row\0" + 源文件原始字节 SHA-256(小写hex) + ":" + 源数据行号(1起始正整数))))`，或等价的确定性不透明哈希；不暴露原始数据。`scripts/ledger_common.py` 提供 `make_h2_row_key(source_sha256, source_row_number)`。
- 导入只验证 `^h2:[0-9a-f]{64}$` 与文件内唯一，不把行键写入业务字段；跨文件不解析父行键或组合组键。

### 3.2 `普通` 行

1. 第 1–18 列语义与 v1 相同；`金额` 必须为非负定点十进制。非退款行不得写负金额。
2. 第 29 列 `是否报销`：`是`/`否` 原样保存 `is_reimburse`；空按 `bx_state != 0` 推导（同 v1/旧导入）。
3. **重导往返精确口径**：
   - 非 `转账`/`借贷` 的普通行第 8 列 `报销`（`bx_state`）与第 29 列 `是否报销`（`is_reimburse`）各自原值保持，允许二者不一致（如 `报销=已报销` + `是否报销=否`）；
   - `转账`/`借贷` 的普通行第 8 列仍恒留空；v2 不承载其历史残留 `bx_state`，重导后 `bx_state` 归一为 0，但 `is_reimburse` 经第 29 列原样保持（显式 `是`/`否`，空则 0/false），预算排除口径不变。
4. 导出触发判定（见 §6）与 `is_reimburse` 相关：`is_reimburse != (exported_bx_state != 0)` **或**（类型为 `转账`/`借贷` 且 `bx_state != 0`）。其中 `exported_bx_state` 是 v1 导出规则实际写入第 8 列的值（`转账`/`借贷` 恒导出空、按 0 计，其余类型即库内 `bx_state`）。因此 `转账`/`借贷` 行历史残留 `bx_state=1/2` 且 `is_reimburse=0/1` 两类均触发 v2。

### 3.3 `退款子单` 行

1. 第 1–18 列只允许：`类型`（必须为 `支出` 或 `收入`，与父单同类型）、`日期`、`金额`（带符号：`支出` 退款必须为正 `> 0`，`收入` 退款必须为负 `< 0`）、`账户`（退款入账账户）、`备注`、`报销`（按该行类型沿用 v1 规则）、`不计收支`、`不计预算`（后三者按 v1 基础校验）。`金额` 用严格有符号十进制定点解析（仅允许可选前导 `-`，不接受 `+`、千分位、浮点），量级不超过 1e13。
2. 必须留空：`大类`、`小类`、`对方账户`、`借贷对方`、`币种`、`优惠`、`手续费`、`原币金额`、`汇率x1000`；非空报 `v2_refund_field_not_allowed`。另按列规则：`借贷方向` 非空报 `v2_loan_role_invalid`，`对方金额` 非空报 `v2_target_amount_not_allowed`，`到期还款日` 非空报 `v2_due_date_not_allowed`，`手续费含金额` 非空报 `v2_fee_included_invalid`，`组合组键`/`组合组名` 非空报 `v2_combo_invalid`，`是否报销` 非空报 `v2_is_reimburse_invalid`。`收付状态` 非空报 `paid_state_not_allowed`。
3. `父行键` 必须引用同文件唯一一条 `普通` 且类型为 `支出`/`收入` 的行；否则 `v2_parent_key_invalid`。父单与退款行类型不一致报 `v2_refund_parent_mismatch`。符号错误报 `v2_refund_sign_invalid`（列 `金额`）。
4. 落库语义（App 后续卡实现）：`detail_type=4`、`from_src=5`、`refund_parent_id=父单新 id`、`account_id=账户列`、`amount_cents=金额`（带符号）、`time_ms=日期列`、`remark=备注列`；币种按主币 identity（快照列必须为空）。本 Skill 只做离线校验，不写 App 数据库。

### 3.4 `退款差额` 行

1. `类型` 必须为 `支出` 或 `收入` 且与父单一致；`金额` 为非负定点十进制（可为零），不得为负（负号由 `parse_decimal_cents` 报 `amount_invalid`）。`父行键` 规则与 `退款子单` 相同。
2. 退款行禁止字段与 `退款子单` 相同（`v2_refund_field_not_allowed` 及对应列稳定码）。
3. 每个父单最多一条 `退款差额`；同父单第二条及以后报 `v2_refund_duplicate_diff`（列 `行角色`）。
4. 落库语义：`detail_type=同父单（支出/收入）`、`from_src=5`、`refund_parent_id=父单新 id`、`account_id=账户列`、`amount_cents=金额`、`time_ms=日期列`、`remark=备注列`（空时按 App 默认「退款差额」）；差额行不计入父单 `refund_amount_cents`。

### 3.5 父单与退款金额累计

1. 父单 `refund_amount_cents` 由有效 `退款子单` 的 `amount_cents` 绝对值之和重算（对齐 App `repo/detail.rs` 口径）；累计超过父单 `金额` 报 `v2_refund_over_amount`（列 `金额`，定位引用该父单的父行；整单结构拒）。
2. `退款差额` 不计入该累计。父单行本身不写 `refund_amount_cents` 列（避免双份真相）。
3. 同一事务重建父单→子单/差额行；任一结构/校验错误默认整单拒绝、零写入；坏行跳过（ADR-0096）不适用于结构错误。

### 3.6 组合组与退款组互斥

1. `组合组键` 仅 `普通` 行可填，值必须为 `c2:[0-9a-f]{64}`；`组合组名` 无键必须为空，同键非空组名必须一致。Skill 生成可用 `c2:` + 确定性 SHA-256（`make_c2_combo_key`）；不透明、不暴露原文。
2. **退款父单不得填写 `组合组键` 或 `组合组名`**：凡被任何 `退款子单`/`退款差额` 的 `父行键` 引用到的 `普通` 行（以及导出时 DB `refund_amount_cents > 0` 的父单）都是退款父单；退款父单同时属于组合组报结构错误 `v2_combo_invalid`，整单稳定拒绝、零写入、不进入坏行跳过。退款子单/差额行本身也不得填写组合字段（同样 `v2_combo_invalid`）。因此合法文件内退款组与组合组天然互不相交。
3. **导入侧 vs 导出侧**：`v2_combo_invalid` 只负责校验 v2 **文件结构**；现有 DB 因历史写入可能存在组合成员同时是退款父单/退款组成员，该 DB 重叠由 App 导出前预检 blocking `export_refund_combo_overlap` 拦截（v1/v2/图文包一律零文件，见 §7）。Skill 不新增导出逻辑，只校验文件结构。
4. 组合组导入后以组内首行新 id 作为 `combo_group_id` 锚点，组内每行写同一组名；组内金额/账户分摊不变。重复导入同文件由文件指纹/业务重复规则拦截。

### 3.7 其它新字段落库映射

- `借贷方向` → `details.loan_role`（空沿用 App 现有二级分类名推断；重导后余额逐账户一致）。
- `对方金额` → `details.target_amount_cents`（转账与借贷均覆盖；空表示 `None`）。不猜汇率。
- `到期还款日` → `details.due_date_ms`（按调用方 `utc_offset_ms` 把本地 `YYYY-MM-DD HH:MM:SS` 转 UTC 毫秒；仅借贷可设）。
- `手续费含金额` → `details.fee_included`（`是`=1，空=0）。
- `是否报销` → `details.is_reimburse`（规则见 §2.2/§3.2）。
- 组合组 → `details.combo_group_id` / `details.combo_name`（§3.6）。
- 规范 `h1:` `导入键` → `details.import_row_key`；旧明文 `app_key:order_id` 不迁移、不改写，v2 导出时留空并返回 warning `export_import_key_plaintext_omitted`。

## 4. 导入键（`h1:`）生成、校验与重复/冲突报告

1. **格式**：`导入键` 为空，或精确匹配 `^h1:[0-9a-f]{64}$`（小写 hex，ASCII）。`app_key:order_id`、大写 hex、前缀错误、长度不符、空白等一律 `v2_import_key_invalid`，整单拒绝。
2. **生成算法**：`h1:` + 小写 hex(SHA-256(UTF-8(`source_kind` + `"\0"` + `normalized_order_id`))).
   - `source_kind` 为固定小写 ASCII 枚举：`legacy_rstar_csv`、`legacy_xlsx6`、`wechat`、`alipay`、`meituan`、`jd`、`bank`、`xiaoxing`、`qianji`、`shayu`、`shouji`、`rstar_v2`。不接受其它值，不猜测来源。
   - `normalized_order_id`：去除首尾空白，并剥离成对包裹的引号（英文 `"..."`/`'...'` 与中文 `“...”`/`‘...’`，可多层，剥离后再次去首尾空白）；保留大小写与业务字符。规范化后为空则不生成键（写 `NULL`/空，不臆造、不写空串哈希）。
   - 转换 Skill 提供 `scripts/import_key.py make --source-kind <kind> --order-id <原始订单号> [--json]` 与 `ledger_common.make_h1_import_key`，输出 `h1:...` 或 `NULL`；绝不回显原始订单号。
3. **校验**：`scripts/import_key.py validate --value <h1:...> [--json]` 只读返回是否合法；v2 表格校验遇到非法值报 `v2_import_key_invalid`。
4. **文件内重复/冲突报告**：
   - 同文件内两条及以上行使用同一个非空 `导入键`（无论业务字段是否相同）→ `v2_import_key_duplicate`（结构外的业务重复错误，默认整单稳定拒绝、零写入）。`validate_ledger_table.py --json` 把错误按稳定码/行/列脱敏返回，不回显键值；`scripts/import_key.py report --ledger <v2文件>` 可单独只读列出重复的码与涉及行号（不输出键值或订单号）。
   - 与当前账本 live 行 `(book_id, import_row_key)` 相同/冲突（不论业务字段是否一致）→ App 导入默认整单拒绝 `import_key_conflict`、零写入；软删（`deleted=1`）旧行不占唯一索引，同键可再次 live 入库；同文件指纹 `import_fp:{book_id}:{sha256}` 与 `duplicate`/`allow_duplicate` 语义保持。
   - **本版不提供**按导入键跳过、保留为独立行（`import_row_key=NULL`）、覆盖旧值或覆盖撤销等选项；无跳过/独立行/覆盖入口。将来需要须另立 ADR/卡。
   - **v1 不承载 `h1:`**：`standard-ledger-v1` 固定 18 列，没有 `导入键` 列；固定适配器、`safe_convert.py`、`missing-items` 与 v1 导出均不生成 `h1:` 或重复/冲突报告。`h1:` 仅存在于 v2 的第 28 列；Skill 只做校验/生成/报告，不导出 App 账本、不写 App 数据库。
   - 隐私：错误、报告、收据、日志与导出预检均不得出现原始订单号、`h1:` 明文展示或键值回显。

## 5. 导入语义、往返字段与兼容边界

1. **默认导出仍为 v1**：导出范围内所有行都能被 v1 无损表达时，导出 `standard-ledger-v1`（或 `photo-package-v1`），不因 v2 存在就默认 v2。
2. **整文件 v2 触发**（任一满足即整个文件用 v2，同一文件不混用 v1/v2 表头）：
   - 范围内存在有效退款子单/差额行，或父单 `refund_amount_cents > 0`（或退款数据不一致需阻止）；
   - 存在 `借贷` 行，其显式 `loan_role` 与 v1 按二级分类名推断的角色不一致，或分类名不是四个标准名/无小类导致 v1 推断不出同一有效角色；
   - 存在 `target_amount_cents IS NOT NULL` 的转账/借贷行；
   - 存在 `combo_group_id IS NOT NULL` 或非空 `combo_name` 的行；
   - 存在 `due_date_ms IS NOT NULL` 的行（仅借贷可设）；
   - 存在 `fee_included != 0` 的行；
   - 存在 `is_reimburse != (exported_bx_state != 0)` **或**（`detail_type IN (转账, 借贷)` 且 `bx_state != 0`）的行：`exported_bx_state` 为 v1 导出实际写入 `报销` 列的值（`转账`/`借贷` 恒空按 0，其余即库内 `bx_state`）；等价于非转账/借贷行 `is_reimburse != (bx_state != 0)`，以及转账/借贷行 `is_reimburse != 0 OR bx_state != 0`（覆盖 `bx_state=1/2 && is_reimburse=1` 与 `bx_state=1/2 && is_reimburse=0` 两类残留；v2 第 29 列 `是否报销` 原样保存 `is_reimburse`，第 8 列仍按 v1 恒留空，重导后残留 `bx_state` 归一为 0、`is_reimburse` 原值保持）；
   - 存在规范 `h1:` 格式的 `import_row_key`（旧明文键不触发 v2，但预检返回 warning `export_import_key_plaintext_omitted` 且导出留空）。
   对应触发原因稳定码：`v2_trigger_refund`、`v2_trigger_refund_diff`、`v2_trigger_loan_role`、`v2_trigger_target_amount`、`v2_trigger_combo`、`v2_trigger_due_date`、`v2_trigger_fee_included`、`v2_trigger_import_key`、`v2_trigger_is_reimburse`（不含敏感原文）。
3. **不提供强制降级 v1 的入口**：对已触发 v2 的内容自动导出 v2，导出页/文件名/文档/报告标「此文件需新版 Rstar」并给原因码；不静默降级或丢字段。显式降级如需提供须另立 ADR/改签名。
4. **批次与撤销（App 后续实现）**：v2 普通行 `from_src=4`；退款子单 `detail_type=4, from_src=5`；退款差额 `detail_type=同父单（支出/收入）, from_src=5`；本批创建的所有行（含退款子单/差额）一律 `import_batch_id=batch_id`。`undo_import_batch` 软删该批全部行（含 `from_src=5`）并重算账户；撤销后零残留，重导同文件幂等（新 `batch_id`、同明细/余额）。
5. **不随 v2 首版往返**：拆分/合并血缘（`split_parent_id`/`merged_into_id`）、明细关联组（`detail_links`）、核对标记、周期绑定、照片附件（走 `photo-package-v2`/备份/云同步）、成员分摊与其它 `.rstar` 整库备份拥有的内容，如实告知用户；v2 首版 29 列不承诺这些字段。

## 6. 导出前预检（只读；App 内部 Rust；不新增公共 bridge API）

1. **定位与边界**：导出前预检是 Storage 内部只读计划（内部函数如 `export_preflight(book_id, start_ms, end_ms, scope)`），不入 bridge 公共 API、不新增独立 probe 接口或顶层预检 DTO；由既有 `export_csv`/`export_xlsx`（及图文包导出内部）在写任何文件前调用。只读当前目标账本、导出范围 `[start_ms, end_ms]`（0 = 全部）及范围内退款/组合组，不写 DB/config/临时文件/目标文件。预检与写文件使用同一连接锁/同一读快照，保证返回字段与文件版本/内容一致。
2. **`scope` 固定枚举**：`csv`（标准 CSV 导出）、`xlsx`（标准 XLSX 导出）、`photo_package`（带图片图文包导出）。`scope` 只决定按哪条导出路径的格式/能力预检（`photo_package` 在未实施 `photo-package-v2` 时对 v2 触发内容返回 blocking `export_photo_package_v2_required`），不改变导出范围语义：`csv`/`xlsx` 用 `start_ms`/`end_ms`；`photo_package` 目前为整账本导出固定 `start_ms=end_ms=0`，不引入新的范围/筛选枚举。
3. **既有导出响应最小加法字段**（只对既有 `CsvExportDto` 与 `ExportFileDto` 加字段，函数名/参数/返回类型不变；不新增公共预检函数）：
   - `format_version: String`：`"v1"` 或 `"v2"`，与实际写出的文件一致；
   - `needs_v2: bool` 与 `v2_reasons: Vec<String>`：触发原因稳定码列表（§5.2），按稳定顺序、不含敏感原文；
   - `reimportable: bool`：无 blocking 且按预检自动选择的格式导出时为 true；存在 warning 但可导出/重导也为 true；blocking 时不返回 DTO；
   - `issues: Vec<ExportIssueDto>`：按稳定码聚合，最多 200 项，`issues_truncated: bool` 超过时为 true；成功响应的 `issues` 只含 `severity="warning"` 项。`ExportIssueDto { code: String, severity: String（"blocking" / "warning"）, count: i64, reason: String }`；`reason` 为集中 l10n 的脱敏短句/码映射，不含账户/分类/成员名、备注、订单号、路径或原始行文本。`count` 为受影响行数（旧明文键/范围裁剪 warning 为涉及行数/组数）。
   - **blocking 不返回 DTO**：按既有 `BridgeError` 通道返回，消息以稳定前缀 `EXPORT_ERR:<code>` 开头（多个 blocking 码按稳定顺序拼接）；`EXPORT_ERR:` 登记进 ADR-0089 §4 稳定错误前缀表，并在 Dart `format.dart` 的 `errorText`/`userError` 与中英 l10n 补齐映射（App 实现卡）。
   - 图文包导出复用同一内部预检；如需向 UI 暴露同名字段，只对既有 `PhotoExportProbeDto` 做同名字段加法，不新增 probe 函数。
4. **执行语义**：预检先于文件写入；**任一 blocking → 阻止导出、零文件（不建临时文件、不留半文件）**，`reimportable=false`，返回 `EXPORT_ERR:<code>`，不静默丢字段或降级；所有 blocking 在选定 v1/v2 与写文件之前统一判定，对 `csv`/`xlsx`/`photo_package` 与 v1/v2 导出路径一律生效（不提供强制 v1 绕过阻塞的入口）。仅 warning/无问题 → 按 §5 自动选择 v1/v2 并写文件，返回上述字段；UI 展示 warning 与 v2 提示「此文件需新版 Rstar」。
5. **五类「导出成功但重导会失败/不等价」问题判定矩阵**（只读、当前账本 + 导出范围，均含 `deleted=0` 与引用检查）：

| # | 问题类 | 判定 | 级别与稳定码 | 是否需 v2 | 行为/可重导 |
|---:|---|---|---|---|---|
| 1 | 软删/缺失引用 | 导出范围任一 live 行的 `account_id`/`target_account_id`/`group_id`/`category_id`/借贷对方 `counterparty_member_id` 等引用指向 `deleted=1` 或缺失行，或写出的引用名称为空 | **blocking** `export_ref_deleted` | 否（v1/v2 均会重导失败） | 零文件、`reimportable=false`；提示恢复引用或修正流水；不写出旧名字 |
| 2 | 币种不可用或非主币缺快照 | ① 外币快照行（`currency_id != 0` 且非账本主币，带原币/汇率快照）引用的 `currencies` 行 `deleted=1`、`enabled=0`、`decimals` 非 0/2、`decimals_unknown=1` 或缺失 → **blocking** `export_currency_unusable`；② 导出范围内任一行 `currency_id != 0 && currency_id != book_currency_id` 但快照缺失/不完整、无法按 `tabular_import.rs` 外币分支无损写出：**`currency_amount_cents IS NULL`，或 `currency_rate_x1000` 为非法值（`<= 0`、溢出、低于导入校验下限/换算不匹配等；该列 schema 为 `NOT NULL DEFAULT 1000`，正常库不会 NULL，按非法非正值判定）**（否则会被导出成主币 identity、重导后 `currency_id` 变 0） → **blocking** `export_currency_snapshot_missing` | **blocking** `export_currency_unusable` / `export_currency_snapshot_missing` | 否（v1/v2 均不静默降级） | 零文件、`reimportable=false`；① 提示启用币种/改用 0 或 2 位币种/修正行；② 提示修正该行币种或补齐原币金额与汇率快照，不静默丢 `currency_id` |
| 3 | NULL group/category | 非转账行 `group_id IS NULL`（或缺失有效组）→ blocking `export_group_missing`；转账行 DB 残留 `group_id`/`category_id` 非 NULL → 归一为空 warning `export_transfer_category_ignored`；非转账行 `group_id` 有效但 `category_id IS NULL` → warning `export_category_missing` | `export_group_missing` **blocking**；其余 **warning** | 不触发 | 缺组零文件（重导会 `group_required`）；warning 允许导出/重导（仅空小类或转账归一，金额/归属不变），`reimportable=true` 并展示 warning |
| 4 | 自定义借贷分类 | 借贷行：① 有显式 `loan_role`，与 v1 按二级分类名推断的角色不一致或推断不出（自定义名/仅大类/无小类/无分类）→ warning `v2_trigger_loan_role` 并触发 v2；② `loan_role IS NULL` 且分类名非四个标准名/仅大类/无小类/无分类（v1 与 v2 默认推断都会得到 NULL，余额 `ELSE 0` 少算）→ **blocking** `export_loan_role_unresolved` | ① warning + 触发 v2；② **blocking** | ① 是（`借贷方向` 携带显式角色）；② n/a | ① 导出 v2 后可重导、余额逐账户一致，`reimportable=true`；② 零文件、`reimportable=false`，提示先在 App 设置借贷方向或修正分类，不静默导出错误余额 |
| 5 | 不一致退款 / 退款父单与组合组重叠 | ① 范围内父单 `refund_amount_cents != sum(有效 live 退款子单 amount_cents 绝对值)`；或 `from_src=5` 退款子单/差额引用的父单缺失/已删/类型不符/符号非法/重复差额；或父单类型非支出/收入 → **blocking** `export_refund_inconsistent`；② 导出范围内任一 live 行同时满足「属于组合组（`combo_group_id IS NOT NULL` 或 `trim(COALESCE(combo_name,'')) <> ''`，或为同 `combo_group_id` 组合组锚点/成员）」且「为退款父单/退款组成员（`refund_amount_cents > 0` 或存在引用它的 live `from_src=5` 退款子单/差额行）」→ **blocking** `export_refund_combo_overlap`（即使退款金额一致也拦截；否则 v2 会同时写出组合字段与退款结构，触碰 §2/§3.6 的 `v2_combo_invalid`，或只能静默丢字段） | **blocking** `export_refund_inconsistent` / `export_refund_combo_overlap` | 否（先修复） | 零文件、`reimportable=false`；① 提示修复退款数据；② 提示先在 App 移除该行组合归属或处理退款后再导出，不静默丢组合键/组名或退款结构、不产出自身触发 `v2_combo_invalid` 的 v2 文件；**`export_refund_combo_overlap` 对 v1/v2/图文包一律生效，不能用 v1 绕过**；一致且不重叠的退款按 §5 触发 v2 并整组导出 |
| 其他 | 成功响应 warning / 未实施图片包 | 旧明文 `import_row_key` 不导出 → warning `export_import_key_plaintext_omitted`（`count`=涉及行数）；父单不在导出范围、整组不导出且不导出孤立子单 → warning `export_refund_group_out_of_scope`（`count`=组数）；未实施 photo-package-v2 时图片导出含 v2 触发内容 → blocking `export_photo_package_v2_required` | warning / blocking `export_photo_package_v2_required` | 旧明文键不触发 v2；`export_photo_package_v2_required` 不产降级 v1 | warning 允许导出且 `reimportable=true`；图文包 v2 触发 blocking 零文件，提示改用整库备份或待新版 |

6. **只读与隐私**：预检不写任何 DB/config/文件；错误、警告、原因码、日志与响应不含名字/备注/路径/订单号；稳定码与 `count` 可进日志，原始行内容不进日志/receipt/响应。

## 7. 稳定错误码汇总（v2 文件与版本/导出预检）

| 分类 | 稳定码 |
|---|---|
| 版本/表头/读取 | `invalid_header`、`standard_ledger_version_unsupported`、`column_count_mismatch`、`file_too_large`、`too_many_rows`、`too_many_columns`、`field_too_large`、`row_too_large`、`invalid_utf8`、`unsupported_encoding`、`invalid_char`、`invalid_xlsx`、`xml_dtd_forbidden`、`formula_not_allowed`、`external_link_forbidden`、`encrypted_file`、`encrypted_zip`、`unsafe_zip_path`、`unsafe_zip_entry`、`duplicate_zip_entry`、`unsupported_compression` |
| 行角色/行键/父行键/组合 | `v2_row_role_invalid`、`v2_row_key_invalid`、`v2_row_key_duplicate`、`v2_parent_key_invalid`、`v2_refund_parent_mismatch`、`v2_combo_invalid` |
| 退款/借贷/双端/日期/手续费 | `v2_refund_sign_invalid`、`v2_refund_duplicate_diff`、`v2_refund_over_amount`、`v2_refund_field_not_allowed`、`v2_loan_role_invalid`、`v2_target_amount_not_allowed`、`v2_due_date_not_allowed`、`v2_fee_included_invalid`、`invalid_date`、`paid_state_not_allowed` |
| 报销/导入键 | `v2_is_reimburse_invalid`、`v2_import_key_invalid`、`v2_import_key_duplicate` |
| 导出预检（warning/触发/blocking） | warning/触发：`v2_trigger_refund`、`v2_trigger_refund_diff`、`v2_trigger_loan_role`、`v2_trigger_target_amount`、`v2_trigger_combo`、`v2_trigger_due_date`、`v2_trigger_fee_included`、`v2_trigger_import_key`、`v2_trigger_is_reimburse`、`export_transfer_category_ignored`、`export_category_missing`、`export_import_key_plaintext_omitted`、`export_refund_group_out_of_scope`；blocking（`EXPORT_ERR:<code>`）：`export_ref_deleted`、`export_currency_unusable`、`export_currency_snapshot_missing`、`export_group_missing`、`export_loan_role_unresolved`、`export_refund_inconsistent`、`export_refund_combo_overlap`、`export_photo_package_v2_required` |
| 业务重复/冲突（App 导入侧） | `v2_import_key_duplicate`、`import_key_conflict`、`duplicate`、`allow_duplicate`（文件指纹语义保持）；v2 结构错误与业务重复默认整单稳定拒绝、零写入；不进入坏行跳过 |

## 8. 转换 Skill 支持边界与验收

1. **Skill 只做离线校验/转换**：`validate_ledger_table.py` 按版本识别 v1/v2，v1 行为与精确 JSON 输出形状不变；v2 校验要求完整严格 `--ledger-context`（缺失退出 2 并输出 `context_required`），成功 `--json` 输出 `ok:true,mode:"strict_context",deliverable:true` 与 `total_errors:0`，失败按稳定码、行号、列名脱敏返回，退出 1。Skill 不导出 App 账本、不写 App 数据库、不自动建项。
2. **CSV/XLSX 互转**：`csv_xlsx_convert.py` 对 v2 无损互转时保留首行 `#rstar-standard-ledger-v2` 标记、29 列表头与全部新列/导入键；v1 输出仍只有 18 列且绝不含 `h1:` 或 v2 新列；不支持旧 6 表或第三方源格式直转。
3. **固定适配器与 mapping 流程**：旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX 固定适配器、`safe_convert.py` 的 preview/confirm/run/verify 两段确认与 `missing-items` 继续只输出 v1 18 列（不承载 `h1:`），保持严格 context 与已有输出形状；`h1:` 生成/校验/报告通过 `scripts/import_key.py` 与 v2 校验器提供。模型只提 mapping 草案，不直接写最终 18/29 列，不猜歧义或编造未出现列。
4. **不新增导出逻辑**：`export_preflight` 与五类矩阵是 App 内部 Rust 合同，Skill 不实现 App 导出、不做 DB 重叠预检，也不新增网络/子进程/浮点依赖；现有脚本保持 Python 3.8+ 纯标准库、零联网、零子进程、只读输入。
5. **合成示例**：`examples/sample-ledger-v2.csv` 与 `examples/sample-ledger-v2.xlsx` 为 100% 合成 v2 示例（含普通行、组合/借贷/双端/还款日/手续费/报销与 `h1:`），`validate_ledger_table.py <v2文件> --ledger-context examples/sample-ledger-context.json --json` 退出 0 且 `total_errors:0`；`test-vectors/v2-cases.json` 覆盖行角色/行键/父行键/组合互斥、退款父子类型限定（`应付款`/`应收款` 不得作退款父单或退款子行，退款行 `收付状态` 非空拒 `paid_state_not_allowed`）、退款符号/重复差额/超父单、借贷方向/对方金额/还款日/手续费含金额、`是否报销`、`h1:` 非法/重复与转账/借贷残留 `bx_state` 归一 0 的校验/规范化用例；版本拒绝（`standard_ledger_version_unsupported`）、29 列表头与 v2 合成夹具 CSV/XLSX 往返由 `scripts/self_test.py` 覆盖；既有 v1 与 photo 向量只升不降。
