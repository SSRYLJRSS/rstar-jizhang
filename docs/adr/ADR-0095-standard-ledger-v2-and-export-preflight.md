# ADR-0095：标准账本 v2（standard-ledger-v2）与旧版拒绝、默认导出及导出前预检

- 状态：已接受（Accepted，owner 2026-12-22 拍板 Q3 选项 A：升级 v2；默认仍导出 v1，仅账本含 v1 放不下的内容时整文件导出 v2 并提示需新版，新版读新旧、旧版明确拒绝，导出前只读预检并拦截五类问题）；仓库 Skill 源文件名与二进制夹具等结构约定被 [ADR-0105](ADR-0105-skillhub-github-import-text-only-skills.md) 取代（2026-12-27）
- 日期：2026-12-22
- 基线：main @ `ce80198`（`ce80198a7f77c07db9365acb57d8563e44da9fc7`；早期复核基线为 `cd2e578` / `345b7b9`，`345b7b9..ce80198` 的改动未触及本 ADR 引用的 Storage/Bridge 相关文件与行号；Skill/门禁按检查项与章节名引用）
- 关联：`ADR-0077`（单账本主币/账户币种约束）、`ADR-0027`（本地时间/UTC 毫秒）、`ADR-0086`（`refund_parent_id`）、`ADR-0088`（18 列标准单表 v1）、`ADR-0092`（`photo-package-v1`）、[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)（坏行跳过）、[ADR-0097](ADR-0097-account-init-package.md)（账户初始化包）、[ADR-0098](ADR-0098-import-missing-items-confirm-and-create.md)（缺失项确认新建）

## 结论（日常语言）

- 平时导出**仍是旧格式 v1**，普通账本不受影响，旧版 App/旧 Skill 继续能用。
- 只有账本里含有旧格式放不下的内容（退款、非标准分类或与分类名不一致的借贷方向、双端金额、组合支付、借贷还款日、手续费是否含在金额内、订单号去重键、`is_reimburse` 与 v1 实际导出 `报销` 列值不一致或转账/借贷 `is_reimburse != 0 OR bx_state != 0` 残留（含转账/借贷历史 `is_reimburse=true` 或残留 `bx_state`）等）时，才把**整个导出文件**换成新格式 v2（精确 29 列），并在导出页、文件名和文档提示「此文件需新版 Rstar」。
- 新版 App 和转换 Skill 能读 v1 和 v2；旧版 App、旧版 Skill、旧版图文包校验器遇到 v2 会**明确拒绝并提示升级**，不会静默错导、丢字段或只导一半。
- 导出前先做只读预检（App 内部 Rust）：有引用/币种/分类/借贷方向/退款不一致等硬伤时阻止导出并给稳定码，把可恢复的警告随导出返回；v2 由预检自动触发，不允许对 v2 触发内容静默降级。
- v1 规范文件保持原字节不改；v2 是新规范文档、新版本号，不原地扩列。

## 背景

1. 当前唯一标准流水格式是 `standard-ledger-v1` 的精确 18 列单表，CSV 与 XLSX 同构（`docs/import/standard-ledger-v1.md:8-29`；`crates/rstar-storage/src/tabular_import.rs:33-59`）。
2. 当前导出只取 `deleted=0 AND detail_type IN (0,1,2,3) AND from_src<>5` 的行（`tabular_import.rs:1182-1183`、`:1260-1263`），SELECT 不含 `refund_*`/`refund_parent_id`/`loan_role`/`target_amount_cents`/`combo_*`/`due_date_ms`/`fee_included`/`import_row_key`/`is_reimburse` 等字段（`tabular_import.rs:1240-1251`）。这些字段在 schema v13 已存在：`details` 列见 `crates/rstar-storage/src/migrate_v12.rs:77-84,90-135`；`refund_parent_id` 迁移与索引见 `crates/rstar-storage/src/migrate_v13.rs:150-180`；`import_row_key` 唯一索引见 `crates/rstar-storage/src/migrate.rs:336-339`、`migrate_v12.rs:155-156`；`is_reimburse` 由旧导入按 `bx_state != 0` 推导（`tabular_import.rs:827`），不随 v1 导出。导出响应 `CsvExportDto` 只有 `path/rows/amount_sum_cents`（`api.rs:5654-5661`），`ExportFileDto` 只有 `path/rows`（`api.rs:6290-6297`），均无版本/警告/可重导字段（见 §7）。
3. 退款当前不随 v1 往返：退款子单（`detail_type=4`、`from_src=5`、`refund_parent_id=父单`、`account_id=退款入账账户`、带符号 `amount_cents`）与差额行（`detail_type=父单类型`、`from_src=5`）由 `save_detail_refund_on` 写入（`crates/rstar-bridge/src/api_impl/detail.rs:909-1091`）；父单 `refund_amount_cents` 仅统计系统退款子单（`crates/rstar-storage/src/repo/detail.rs:626-642`），`refund_account_id` 不是可靠来源（`api_impl/detail.rs:2742,3197` 置空）。借贷方向写入推断与余额读取口径见 `repo/detail.rs:305-331`、`repo/account.rs:81-143`。
4. owner 2026-12-22 对 Q3 拍板选项 A：升级 v2；默认仍导 v1；只有记录里有 v1 放不下的内容才导 v2 并提示需新版；新版读新旧，旧版明确拒绝；属 C 级需 ADR。

## 决策

### 1. 版本识别与容器

1. **新增规范，不改 v1**：新增 `docs/import/standard-ledger-v2.md`（按仓库惯例附 `.sha256`，LF）。`docs/import/standard-ledger-v1.md` 与 `.sha256` 字节不变（`standard-ledger-v1.md:6`）；`photo-package-v1.md` 与 `.sha256` 保持 `ce80198` 当前字节、93 各卡不改动（当前基线哈希 `86531657fa95d7fc62b98f65890a256d9b3d5a796602037d2a796d041ebfa4d7`，18 列 ledger 声明见 `photo-package-v1.md:18-41`、值域变更条款见 §14 `:360`）。
2. **v2 首条非空记录为版本标记**：CSV 或 XLSX 工作表 `账单`（无则首表）的第一条非空记录必须是单格 `#rstar-standard-ledger-v2`；下一条记录必须是精确 **29 列**表头；数据从再下一条开始（CSV 为第 3 条非空记录起，XLSX 为第 3 行起，允许前面无其它内容；不支持前置说明段）。
3. **版本识别（新版 App / 新 Skill 统一）**：
   - 首条非空记录精确等于 v1 的 18 列表头（`tabular_import.rs:36-59`）→ 按 v1 解析；
   - 首条非空记录精确等于 `#rstar-standard-ledger-v2` → 按 v2 解析；标记后表头/列序必须精确 29 列，否则 `CSV_ERR:invalid_header` / `XLSX_ERR:invalid_header`；
   - 首条非空记录以 `#rstar-standard-ledger-` 开头但不等于 v2 标记 → 稳定错误码 `standard_ledger_version_unsupported`（前缀 `CSV_ERR:`/`XLSX_ERR:`），UI 短句「此文件需新版 Rstar」；不得按 v1/v2 猜测或部分读取；
   - 其他内容仍按现有 `invalid_header`（`tabular_import.rs:126-143`）。
4. **旧版行为（已知且记录）**：旧 App 读 v2 时，第一条记录只有一格，按现逻辑返回 `CSV_ERR:invalid_header` / `XLSX_ERR:invalid_header`，提示仍是「旧导出请先使用 Conversion Skill 转换」（`tabular_import.rs:129,136`）——对 v2 会误导，但不会写入任何数据；新 App 必须给版本码和「需新版 Rstar」短提示。旧 Skill 的校验器只认 v1 表头，对 v2 标记同样稳定失败；旧 `photo-package-v1` 校验器不接受内嵌 v2 ledger（`photo-package-v1.md:39-41`）。
5. **限额与安全**：沿用标准表限额与安全口径（CSV ≤64 MiB、数据行 ≤50,000、UTF-8 容忍 BOM、RFC 4180；XLSX 文件 ≤64 MiB/单 XML ≤16 MiB/累计 XML ≤48 MiB/≤256 条目，拒绝 `<!DOCTYPE`/`<!ENTITY`、路径穿越；`xlsx_import.rs:24-40,486-520`；`standard-ledger-v1.md:12-21`）。报告/错误不回显原始备注、订单号或路径。

### 2. v2 精确 29 列

第 1–18 列名称、顺序和基本值域沿用 v1（`standard-ledger-v1.md:33-52`），但按下列第 19–29 列与“行角色”扩展；其余列仍相同（`是否报销` 追加在第 29 列，不移动既有 19–28 列）：

| 列序 | 列名 | 值域/规则 |
|---:|---|---|
| 19 | `行角色` | `普通` / `退款子单` / `退款差额`；空视为非法（`v2_row_role_invalid`） |
| 20 | `行键` | 必填，文件内唯一；不透明标记 `h2:[0-9a-f]{64}`（ASCII ≤128）；导出算法固定，见下；不得含原始订单号/备注/姓名 |
| 21 | `父行键` | `退款子单`/`退款差额` 必填，引用同文件某条 `普通` 行的 `行键`；其他角色必须留空（`v2_parent_key_invalid`） |
| 22 | `组合组键` | 可选；同组各成员行填同一不透明键（`c2:[0-9a-f]{64}` 或 Skill 生成同格式哈希）；空 = 不属组合；仅 `普通` 行可填；**作为退款父单的 `普通` 行（被任何 `退款子单`/`退款差额` 的 `父行键` 引用，或导出时 DB `refund_amount_cents > 0`）不得填 `组合组键`/`组合组名`（退款组与组合组不得重叠，见 §3.6；违者结构错误 `v2_combo_invalid`）**；其它角色/非法值 `v2_combo_invalid` |
| 23 | `组合组名` | 可选；同一 `组合组键` 的非空组名必须一致；无 `组合组键` 时必须为空；**退款父单不得填（`v2_combo_invalid`）** |
| 24 | `借贷方向` | 仅 `借贷` 的 `普通` 行可填：`借入`/`收款`/`借出`/`还款`（映射 `borrow_in`/`collect`/`lend_out`/`repay`，见 `repo/detail.rs:324-328`、`repo/account.rs:102-125`）；其他类型/行角色必须留空；空 = 沿用现有二级分类名推断；非法值 `v2_loan_role_invalid` |
| 25 | `对方金额` | 仅 `转账`/`借贷` 的 `普通` 行可填；按账本主币小数位的非负定点十进制 `0..=1e13`（整数分）；空 = 回退 `金额`（`target_amount_cents=None`）；其他类型非空拒 `v2_target_amount_not_allowed` |
| 26 | `到期还款日` | 仅 `借贷` 的 `普通` 行可填；本地时间 `YYYY-MM-DD HH:MM:SS`（按调用方 `utc_offset_ms` 转 UTC 毫秒，规则同 `tabular_import.rs:163-227`）；空 = 无；仅借贷可设（现有写入校验见 `api_impl/detail.rs:1558-1560`）；其他类型非空拒 `v2_due_date_not_allowed` |
| 27 | `手续费含金额` | `是` 或空；写入 `fee_included`（布尔）；其他值 `v2_fee_included_invalid`；退款行必须留空 |
| 28 | `导入键` | 可选；空或规范化不可逆键 `h1:[0-9a-f]{64}`（见 §4）；非空非法值 `v2_import_key_invalid`；**不导出/不接受既有自动记账明文 `app_key:order_id`** |
| 29 | `是否报销` | 可选：`是` / `否` / 空；仅 `普通` 行可填（普通行的转账/借贷也可填，用于保留历史 `is_reimburse`；`报销`（`bx_state`）列本身仍按 v1 规则对转账/借贷留空），直接写回 `is_reimburse`（`是`=true、`否`=false）；空按 `bx_state != 0` 兼容（同 v1/旧导入推导，`tabular_import.rs:827`）；非 `普通` 行非空或其它值拒 `v2_is_reimburse_invalid` |

`行键` 导出算法固定为：`h2:` + 小写 hex(SHA-256(UTF-8("rstar-ledger-v2-row\0" + `book_id` + ":" + `detail_id`))`。转换 Skill 生成时用同一格式但域分隔串为 `"rstar-ledger-v2-skill-row\0" + 源文件 SHA-256 + ":" + 源数据行号`（或等价确定性哈希），不暴露原始数据。导入只验证格式与文件内唯一，不把 `行键` 当业务字段展示/落库；跨文件关系见 §5。

### 3. 行角色与退款重建口径

1. **`普通` 行**：第 1–18 列语义与 v1 相同；`金额` 必须非负（同 `parse_strict_amount_cents`，`tabular_import.rs:230-268`）。`退款子单`/`退款差额` 以外的行不得把 `金额` 写负数。第 29 列 `是否报销` 对 `普通` 行写入 `details.is_reimburse`（显式 `是`/`否` 与 `bx_state` 独立保存；空按 `bx_state != 0`），因此历史值若与 v1 实际导出的 `报销` 列值推导不一致——即 `is_reimburse != (exported_bx_state != 0)`，其中 `exported_bx_state` 是 v1 导出规则实际写入 `报销` 列的值（`转账`/`借贷` 行恒导出空串按 0，`tabular_import.rs:1338-1346`；非 `转账`/`借贷` 行即 DB `bx_state`）——也能原样往返（导出见 §6/§7）：v1 重导只按导出的 `报销` 列推导 `is_reimburse`，所以 `转账`/`借贷` 行即使 DB `bx_state=1` 且 `is_reimburse=true`，其 `exported_bx_state` 仍为 0、属于不一致并触发 v2，避免重导后静默变成 `is_reimburse=false` 而改变预算口径；此外 `转账`/`借贷` 行只要 `is_reimburse != 0` 或历史残留 `bx_state != 0` 也一律触发 v2（§6.2）。**重导往返精确口径（定死）**：非 `转账`/`借贷` 的 `普通` 行第 8 列 `报销`（`bx_state`）与第 29 列 `是否报销`（`is_reimburse`）各自原值保持；`转账`/`借贷` 的 `普通` 行第 8 列仍按 v1 规则恒留空（v2 不承载其历史残留 `bx_state`），重导后残留 `bx_state` 归一为 0，但 `is_reimburse` 经第 29 列原样保持（预算排除口径不变）。`退款子单`/`退款差额` 行的 `是否报销` 必须留空（非空拒 `v2_is_reimburse_invalid`）。
2. **`退款子单` 行**：落库为 `detail_type=4`、`from_src=5`、`refund_parent_id=父单新 id`、`account_id=账户列`、`amount_cents=金额`（带符号）、`time_ms=日期列`、`remark=备注列`；`类型` 填父单的 `支出`/`收入` 用于符号与归属校验：支出退款金额必须为正、收入退款必须为负（对应 `api_impl/detail.rs:981-986`），符号错误 `v2_refund_sign_invalid`；分类/对方账户/币种快照/优惠/手续费/借贷/到期还款日/手续费含金额/组合字段必须为空；`货币`列与汇率快照列留空，入库按主币 identity（同 `api_impl/detail.rs:996-1024`）。
3. **`退款差额` 行**：落库为 `detail_type` 同父单（`支出`/`收入`）、`from_src=5`、`refund_parent_id=父单新 id`、`account_id=账户列`、`amount_cents=金额`（非负）、`time_ms=日期列`、`remark=备注列`（空时按现有默认「退款差额」，`api_impl/detail.rs:1064`）；每个父单最多一条差额行（同 `api_impl/detail.rs:1028-1038` 的 `LIMIT 1` 语义），多条拒 `v2_refund_duplicate_diff`；父单类型必须与行 `类型` 一致，否则 `v2_refund_parent_mismatch`。
4. **父单与校验**：`退款子单`/`退款差额` 引用的 `父行键` 必须指向同文件一条 `普通` 行且父单类型为支出/收入，否则 `v2_parent_key_invalid`；父单 `refund_amount_cents` 由有效退款子单 `amount_cents` 绝对值之和重算（对齐 `repo/detail.rs:626-642`），累计超过父单金额拒 `v2_refund_over_amount`；差额行不计入 `refund_amount_cents`。父单行本身不写 `refund_amount_cents` 列（避免双份真相；导出若发现库内 `refund_amount_cents` 与子单合计不一致，按 §7 导出前预检稳定阻塞码处理，不静默丢）。
5. **统计/预算口径不变**（写死，不随格式改）：父单普通收支/预算贡献 = `amount_cents - refund_amount_cents`（`repo/detail.rs:112-153`）；退款子单不进普通收支；差额行按普通收支行参与；账户余额重算按父单、退款子单、差额行各自账户腿聚合（`repo/account.rs:81-143`）；`refund_account_id` 仍为遗留字段，不写入、不作为来源。
6. **同一事务**：v2 导入先解析全文件建行图（父/子/差额/组合组引用与行键唯一），全部校验通过后在单事务内按父单→子单/差额行顺序写入并 `recalc_balance` 涉及账户；任何校验/写入失败回滚零写入（默认整单拒绝；坏行跳过仅限纯行级错误，见 [ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)，结构错误不入跳过）。**退款组与组合组不得重叠（结构规则，定死）**：作为退款父单的 `普通` 行（被任何 `退款子单`/`退款差额` 的 `父行键` 引用，或导出时 DB `refund_amount_cents > 0`）不得填 `组合组键`/`组合组名`，违者结构错误 `v2_combo_invalid` 整单稳定拒绝、零写入、不进入坏行跳过；退款子单/差额行本身不得填组合字段、也不可作组合成员；**其它重叠路径不成立**（组合组键仅 `普通` 行可填，退款子单/差额行被禁止填组合字段，故组重叠只可能经由「退款父单同时是组合成员」这一条路径，本规则直接封死），因此退款组与组合组在合法文件内互不相交。**导入侧 vs 导出侧职责（定死）**：`v2_combo_invalid` 只负责导入 v2 文件时的结构拒绝；**现有 DB** 因历史/旧写入（`save_detail_refund_on` 未禁止组合成员被退款）可能存在「同一 live 行既是组合组成员——`combo_group_id IS NOT NULL` 或 `trim(COALESCE(combo_name,'')) <> ''`——又是退款父单/退款组成员（`refund_amount_cents > 0` 或存在 live `from_src=5` 退款子单/差额行引用它）」的状态；导出路径不得把它写成一个自身会触发 `v2_combo_invalid` 的 v2 文件，也不得静默省略组合字段/退款子单或降级为不等价文件。该 DB 重叠由 §7 导出前预检 blocking `export_refund_combo_overlap`（`EXPORT_ERR:export_refund_combo_overlap`）在选定/写出 v1 或 v2 之前拦截（v1/v2/图文包导出同样生效，不能用 v1 绕过），零文件、提示先在 App 移除该行组合归属或处理退款后再导出。同步 Skill 校验/文档（`validate_ledger_table.py`/`standard-ledger-v2.md`：Skill 只校验文件结构 `v2_combo_invalid`，不新增导出逻辑）与测试。**引用组闭合（定死）**：退款组（父单 `普通` 行 + 全部 `退款子单`/`退款差额` 行）与组合组（同 `组合组键` 的全体成员）是跳过的原子单位；任一组员的纯行级错误使整组必须一并跳过（全部组员列入 `skipped_lines`），只列部分或试图单独跳过父单 → `skip_group_incomplete` 整单零写入，不得部分落库；**必跳整组（`groups.has_invalid_line=true`）的全部成员（坏行、无错误行及仅缺 Q2 项者）统一计入 `invalid_rows`（组级坏），不计入 `valid_rows`/`needs_mapping_rows`，不进 `missing_items`、不要求 resolution（计数归属见[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) §2.1/§3.3 与 ADR-0098 §1.5/§3.1）**（详见[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) §1.5/§3.3）。
7. **批次归属与撤销（定死）**：v2 普通行 `from_src=4`；`退款子单` 为 `detail_type=4, from_src=5`、`退款差额` 为 `detail_type=同父单（支出/收入）, from_src=5`（`detail_type` 既有规则不变；对应 `api_impl/detail.rs:909-1091`）；**本批创建的所有行（含退款子单/差额行）一律 `import_batch_id=batch_id`**；`undo_import_batch(batch_id)` 软删当前账本该批全部 `import_batch_id=batch_id` 的行（含 `from_src=5` 子单/差额）、置批次 `status=2, deleted=1` 并重算涉及账户，撤销后零残留；重导同文件幂等（新 `batch_id`、同明细/余额）。不得把退款子单/差额行排除在批次归属或撤销之外，也不得对普通行/退款行逐行使用不同 `import_batch_id`。

### 4. 行级去重键与其它新字段

1. **`导入键` 规范化**：`h1:` + 小写 hex(SHA-256(UTF-8(`source_kind` + "\0" + `normalized_order_id`)))。`source_kind` 为固定小写 ASCII 枚举（如 `legacy_rstar_csv`/`legacy_xlsx6`/`wechat`/`alipay`/`meituan`/`jd`/`bank`/`rstar_v2`，Skill 写入 `mapping.source_format` 的固定 id）；`normalized_order_id` 去首尾空白与包裹引号，保留大小写与业务字符，为空则不生成键（写 `NULL`，不臆造）。作用域与唯一索引沿用 `(book_id, import_row_key)` 且仅约束 live 行（`migrate.rs:336-339`、`migrate_v12.rs:155-156`）；错误/报告/收据不出现原始订单号或键明文展示。
2. **既有自动记账明文键**：`auto.rs:1631-1637,1796` 写入的 `app_key:order_id` 明文不迁移、不改写；v2 导出时若库内 `import_row_key` 不是规范 `h1:`+64hex，则 `导入键` 留空并在 §7 导出预检返回警告「旧明文键未导出（避免泄露订单号）」，不静默泄露、不假装可去重。
3. **业务重复/冲突默认整单拒绝**：
   - **文件内 `行键` 重复/缺失/非法是结构错误**，与业务去重 `导入键` 分开：`v2_row_key_invalid`（缺失/格式非法）/`v2_row_key_duplicate`（重复）；另有 `父行键` 悬空/类型不符 `v2_parent_key_invalid`、重复差额 `v2_refund_duplicate_diff`、组合组不一致/退款父单填组合组键 `v2_combo_invalid` 等结构错误（**退款父单与组合组不得重叠，违者 `v2_combo_invalid`，见 §3.6**）。**所有结构错误一律整单稳定拒绝、零写入，不进入 Q4 坏行跳过，不部分落库**。
   - **业务重复/冲突（同文件内重复 `导入键`，或 `(book_id, import_row_key)` 命中当前账本 live 行，不论业务字段一致或不同）**：默认整单稳定拒绝、零写入（稳定码如 `v2_import_key_duplicate`/`import_key_conflict`，实现卡锁定最终码/文案+中英 l10n）。**本版不提供按导入键跳过、保留为独立行（`import_row_key=NULL`）、覆盖旧值或覆盖撤销**；同文件指纹 `import_fp:{book_id}:{sha256}` 与现有 `duplicate`/`allow_duplicate` 语义保持；软删（`deleted=1`）旧行不占唯一索引，同键可再次 live 入库。若将来需要跳过/覆盖等选择，另立 ADR/卡，不在本版承诺。
4. **软删/撤销与唯一索引**：`undo_import_batch` 软删本批全部行（含退款子单/差额行）后，旧行不在唯一索引内，同文件可重导；重导结果幂等（新 `batch_id`、同明细/余额）。并发/重复写入触发唯一索引冲突时回滚当前事务，不吞非唯一约束错误。
5. **借贷方向**：`普通` 借贷行的 `借贷方向` 写入 `details.loan_role`；空则沿用现有写入推断（`repo/detail.rs:309-331`），重导后与导出前余额逐账户一致。v2 导出时写库内显式 `loan_role`（借入/收款/借出/还款映射），为空留空（无显式方向且分类名推断不出时由 §7 导出预检阻塞，不静默导出错误余额）。
6. **对方金额/组合/到期还款日/手续费含金额/是否报销**：分别直接写 `target_amount_cents`（转账与借贷都覆盖；余额 SQL 见 `repo/account.rs:91-127`）、`combo_group_id`/`combo_name`、`due_date_ms`、`fee_included`、`is_reimburse`（第 29 列，空按 `bx_state != 0`）；组合组导入后以组内首行新 id 作为 `combo_group_id` 锚点（对齐 `api_impl/detail.rs:2101` 的组锚点语义），组内每行写同一组名；重复导入同一文件不得重建重复组（按文件指纹约束；业务重复整单拒）。

### 5. 跨文件引用与 photo-package 关系

1. **引用只在文件内解析**：v2 的 `父行键`/`组合组键` 只解析同文件行；悬空引用/重复行键/缺失行键/父单类型不符/重复差额/组合组不一致等结构错误**一律整单稳定拒绝、不进坏行跳过**，不猜、不跨文件自动挂接。跨文件重导同文件由文件指纹与导出幂等保证；导出范围裁剪（区间/筛选）不得只导出退款子单而漏父单：导出查询把范围内父单与其 `from_src=5` 子单/差额行作为同一组纳入（若父单不在范围则该组不导出并在 §7 预检返 warning `export_refund_group_out_of_scope`，不导出孤立子单）。**引用组跳过**：退款组/组合组必须整组列入 `skipped_lines`，部分组员或父单单独跳 → `skip_group_incomplete`（[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) §1.5/§3.3）；预检通过 `groups` 返回组关系；合法文件内两组互不重叠（退款父单不得填组合组键，§3.6），违者结构错误 `v2_combo_invalid` 整单拒。
2. **`photo-package-v1` 保持冻结**：它只允许内嵌 v1 的 18 列 `ledger.csv/xlsx`（`photo-package-v1.md:18-41`、§14 `:360`），遇到 v2 ledgers/新顶层文件/版本字段必须拒绝，不静默跳过。
3. **`photo-package-v2`（Phase 2 卡 `93-P2-9`）**：当导出含 v2 触发内容且用户选带图片导出时，使用新版本 `photo-package-v2`（新文档 `docs/import/photo-package-v2.md`；包结构/照片限额沿用 v1，但 manifest `format:"photo-package-v2"`、ledger 为 v2，允许 v2 行角色；照片只挂 `普通` 行，`退款子单`/`退款差额` 不挂图；`photos.csv` 的 `数据行号` 按 v2 ledger 数据行 1..N 计）。旧 App/旧 Skill/旧 `photo-package-v1` 必须明确拒绝 `photo-package-v2`。若实现时选择先不提供 photo-package-v2，则带 v2 触发内容的图片导出必须在 §7 导出预检以 blocking `export_photo_package_v2_required` 明确拒绝并提示改用 v1（会丢字段）/整库备份，不能静默把 v2 内容降级成 v1。

### 6. 默认导出与 v2 触发规则

1. **默认 v1**：导出范围内所有要导出的行都能被 v1 无损表达时，默认导出 `standard-ledger-v1`（CSV/XLSX/图文包 v1），不因 v2 存在就默认 v2。
2. **整文件 v2 触发**（任一满足即整个文件用 v2，不做同文件混合表头）：
   - 范围内存在有效退款子单/差额行，或父单 `refund_amount_cents > 0`（或退款数据不一致需按 §3 告警/阻止）；
   - 存在 `借贷` 行，其显式 `loan_role` 与 v1 重导可由二级分类名推断出的角色不一致，或分类名不是四个标准名/无小类导致 v1 推断不出同一有效角色（标准分类名且一致时 v1 可无损表达，不触发）；
   - 存在 `target_amount_cents IS NOT NULL` 的转账/借贷行；
   - 存在 `combo_group_id IS NOT NULL` 或非空 `combo_name` 的行；
   - 存在 `due_date_ms IS NOT NULL` 的行（仅借贷可设，`api_impl/detail.rs:1558-1560`）；
   - 存在 `fee_included != 0` 的行；
   - 存在 `is_reimburse != (exported_bx_state != 0)` **或**（`detail_type IN (转账, 借贷)` 且 `bx_state != 0`）的行：`exported_bx_state` 为按 v1 导出规则实际写入 `报销` 列的值（`转账`/`借贷` 行恒导出空串、按 0 计，`tabular_import.rs:1338-1346`；非 `转账`/`借贷` 行即 DB `bx_state`）。等价表述：`detail_type IN (转账, 借贷)` 且 `(is_reimburse != 0 OR bx_state != 0)`，以及非 `转账`/`借贷` 行 `is_reimburse != (bx_state != 0)`。覆盖 `is_reimburse=1 && bx_state=0`、`is_reimburse=0 && bx_state=1` 以及转账/借贷历史残留（`bx_state=1/2 && is_reimburse=1`、`bx_state=1/2 && is_reimburse=0`，导出 `报销` 列均为空）的情况；v2 第 29 列 `是否报销` 原样保存 `is_reimburse`，转账/借贷第 8 列仍按 v1 恒留空，重导后残留 `bx_state` 归一为 0、`is_reimburse` 原值保持（旧 v1 重导只按导出的空 `报销` 列推导 `is_reimburse` 而变为 false/改变预算口径，`repo/detail.rs:139-153`）；非转账/借贷行第 8 列与第 29 列各自原值保持；
   - 存在规范 `h1:` 格式的 `import_row_key`（旧明文键不触发但 §7 导出预检返回 warning 不导出）。
3. **提示与显式降级**：触发 v2 时导出页/文件名/文档/报告明确标「此文件需新版 Rstar」并说明触发原因（稳定原因码 `v2_reasons`，不含敏感原文）；本版对已触发 v2 的内容自动导出 v2，**不提供强制降级为 v1 的入口（相当于阻止导出），不静默降级**；若未来要显式选 v1 并二次确认丢失字段，须另立 ADR/改签名（C 级）。
4. **旧版读取**：旧 App/旧 Skill/旧 `photo-package-v1` 遇 v2 必须非 0/稳定拒绝、零写入（旧 App 已知 `invalid_header` 误导记录在 §1.4）；新版读未知更新版本给 `standard_ledger_version_unsupported`；不静默错导。

### 7. 导出前预检（只读；App 内部 Rust；不新增公共 bridge API 函数）

1. **定位与边界**：导出前预检是 Storage 的内部只读计划（内部函数如 `export_preflight(book_id, start_ms, end_ms, scope)`，不入 bridge 公共 API），由既有 `export_csv`/`export_xlsx`（以及图文包导出内部）在写任何文件前调用；只读当前目标账本、导出范围 `[start_ms,end_ms]`（传 0 = 全部）及范围内退款/组合组，不写 DB/config/临时文件/目标文件。**`scope` 取值（内部枚举 `ExportScope`）固定为 `csv`（标准 CSV 导出）、`xlsx`（标准 XLSX 导出）、`photo_package`（含图片的图文包导出）**：只决定按哪个导出路径的格式/能力做预检（`photo_package` 在未实施 `photo-package-v2` 时对 v2 触发内容返回 blocking `export_photo_package_v2_required`；`csv`/`xlsx` 不检查图片包限制），不改变导出范围语义——`csv`/`xlsx` 用 `start_ms`/`end_ms`（0 = 全部，`start_ms>0` 为区间，与现有导出 API 一致），`photo_package` 目前为整账本导出固定传 `start_ms=end_ms=0`，不引入新的范围/筛选枚举。**不新增 `export_preflight` bridge API，也不新增独立预检接口或顶层预检 DTO（仅新增嵌套值对象 `ExportIssueDto`）**。
2. **最小增量响应 DTO（C 级；先说明为何现有响应不够）**：现有 `CsvExportDto` 只有 `path/rows/amount_sum_cents`、`ExportFileDto` 只有 `path/rows`（`api.rs:5654-5661,6290-6297`），无法承载「导成 v1 还是 v2 / 需要 v2 的原因 / 是否有需用户知晓的警告 / 是否可无损重导」。因此只对这两个既有响应 DTO 做**加法字段**（函数名/参数/返回类型不变，FRB 重新生成 + `.so` 刷新，C 级）：
   - `format_version: String`（`"v1"`/`"v2"`，与实际写出的文件一致）；
   - `needs_v2: bool` 与 `v2_reasons: Vec<String>`（触发原因稳定码，如 `v2_trigger_refund`/`v2_trigger_refund_diff`/`v2_trigger_loan_role`/`v2_trigger_target_amount`/`v2_trigger_combo`/`v2_trigger_due_date`/`v2_trigger_fee_included`/`v2_trigger_import_key`/`v2_trigger_is_reimburse`）；
   - `reimportable: bool`（无 blocking 问题且按预检自动选择的格式导出时为 true；存在 warning 但导出/重导可成功也为 true）；
   - `issues: Vec<ExportIssueDto>`（按稳定码聚合，最多 200 项；`issues_truncated: bool` 超过时为 true；成功响应的 `issues` 只含 `severity="warning"` 项，blocking 走错误通道不返回 DTO）：`ExportIssueDto { code: String, severity: String（"blocking" / "warning"）, count: i64, reason: String }`。`reason` 为集中 l10n 的脱敏短句/码映射，不含账户/分类/成员名、备注、订单号、路径或原始行文本。
   - **blocking 不返回 DTO**：按现有 `BridgeError` 通道返回，消息以稳定前缀 `EXPORT_ERR:<code>` 开头（多个 blocking 码按稳定顺序拼接）；实现卡锁定最终码/前缀、聚合顺序与中英 l10n 文案。**`EXPORT_ERR:` 作为新增机器错误前缀，必须登记进 ADR-0089 §4 稳定错误前缀表，并在 Dart `format.dart` 的 `errorText`/`userError` 分派与中英 l10n 中补齐映射、补映射测试（93-P2-4；不改既有前缀/既有断言）**。
   - 图文包导出复用同一内部预检；如需向 UI 暴露同样字段，只对既有 `PhotoExportProbeDto` 做同名字段加法（C 级），不新增 probe 函数。
3. **执行语义**：
   - 预检先于文件写入；**任一 blocking 问题 → 阻止导出、零文件（不建临时文件/不留半文件）**，`reimportable=false`，返回 `BridgeError`（`EXPORT_ERR:<code>`），不静默丢字段或降级；**所有 blocking 在选定 v1/v2 与写文件之前统一判定、对 `csv`/`xlsx`/`photo_package` 与 v1/v2 导出路径一律生效**（不提供强制 v1 绕过阻塞的入口）；
   - 仅 warning/无问题 → 按 §6 自动选择 v1/v2 并写文件，响应返回 `format_version/needs_v2/v2_reasons/reimportable/issues`；UI 展示 warning 与 v2 提示（「此文件需新版 Rstar」）；
   - 本版不提供对已触发 v2 内容强制导 v1 的入口（阻止降级）；显式降级如需提供另立 ADR/卡（C 级）；
   - 预检与写文件使用同一连接锁/同一读快照，保证返回字段与文件版本/内容一致；`issues.count` 为受影响行数（多个稳定码按码聚合），旧明文键/范围裁剪 warning 的 `count` 为涉及行数/组数。
4. **五类「导出成功但重导会失败/不等价」问题判定矩阵（只读、当前账本 + 导出范围）**：

| # | 问题类 | 判定（DB/范围事实；均含 `deleted=0` 范围与引用检查） | 级别与稳定码 | 是否需 v2 | 行为/可重导 |
|---:|---|---|---|---|---|
| 1 | 软删/缺失引用 | 导出范围任一 live 行的 `account_id`/`target_account_id`/`group_id`/`category_id`/借贷对方 `counterparty_member_id` 等引用指向 `deleted=1` 或缺失行，或写出的引用名称为空 | **blocking** `export_ref_deleted` | 否（v1/v2 均会重导失败） | 零文件、`reimportable=false`；提示恢复引用或修正流水；不写出旧名字 |
| 2 | 币种不可用或非主币缺快照 | ① 外币快照行（`currency_id != 0` 且非账本主币，带原币/汇率快照）引用的 `currencies` 行 `deleted=1`、`enabled=0`、`decimals` 非 0/2、`decimals_unknown=1` 或缺失（对齐 `tabular_import.rs:487-514`）→ **blocking** `export_currency_unusable`；② 导出范围内任一行 `currency_id != 0 && currency_id != book_currency_id` 但快照缺失/不完整、无法按 `tabular_import.rs:1361-1372` 外币分支无损写出：**`currency_amount_cents IS NULL`，或 `currency_rate_x1000` 为非法值（`<= 0`、溢出、低于导入校验下限/换算不匹配等；该列 schema 为 `NOT NULL DEFAULT 1000`，正常库不会 NULL，按非法非正值判定）**（否则会被导出成主币 identity、重导后 `currency_id` 变 0）→ **blocking** `export_currency_snapshot_missing` | **blocking** `export_currency_unusable` / `export_currency_snapshot_missing` | 否（v1/v2 均不静默降级） | 零文件、`reimportable=false`；① 提示启用币种/改用 0 或 2 位币种/修正行；② 提示修正该行币种或补齐原币金额与汇率快照，不静默丢 `currency_id` |
| 3 | NULL group/category | 非转账行 `group_id IS NULL`（或缺失有效组）→ blocking `export_group_missing`；转账行 DB 残留 `group_id`/`category_id` 非 NULL → 归一为空 warning `export_transfer_category_ignored`；非转账行 `group_id` 有效但 `category_id IS NULL` → warning `export_category_missing` | `export_group_missing` **blocking**；其余 **warning** | 不触发 | 缺组零文件（重导会 `group_required`）；warning 允许导出/重导（仅空小类或转账归一，金额/归属不变），`reimportable=true` 并展示 warning |
| 4 | 自定义借贷分类 | 借贷行：① 有显式 `loan_role`，与 v1 按二级分类名推断的角色不一致或推断不出（自定义名/仅大类/无小类/无分类）→ warning `v2_trigger_loan_role` 并触发 v2；② `loan_role IS NULL` 且分类名非四个标准名/仅大类/无小类/无分类（v1 与 v2 默认推断都会得到 NULL，余额 `ELSE 0` 少算，`repo/account.rs:98-127`）→ **blocking** `export_loan_role_unresolved` | ① warning + 触发 v2；② **blocking** | ① 是（`借贷方向` 携带显式角色）；② n/a | ① 导出 v2 后可重导、余额逐账户一致，`reimportable=true`；② 零文件、`reimportable=false`，提示先在 App 设置借贷方向或修正分类，不静默导出错误余额 |
| 5 | 不一致退款 / 退款父单与组合组重叠 | ① 范围内父单 `refund_amount_cents != sum(有效 live 退款子单 amount_cents 绝对值)`（`repo/detail.rs:626-642`）；或 `from_src=5` 退款子单/差额引用的父单缺失/已删/类型不符/符号非法/重复差额；或父单类型非支出/收入 → **blocking** `export_refund_inconsistent`；② 导出范围内任一 live 行同时满足「属于组合组（`combo_group_id IS NOT NULL` 或 `trim(COALESCE(combo_name,'')) <> ''`，或为同 `combo_group_id` 组合组锚点/成员）」且「为退款父单/退款组成员（`refund_amount_cents > 0` 或存在引用它的 live `from_src=5` 退款子单/差额行）」→ **blocking** `export_refund_combo_overlap`（即使退款金额一致也拦截；否则 v2 会同时写出 `组合组键`/`组合组名` 与 `退款子单`/`退款差额`，触碰 §2/§3.6 的 `v2_combo_invalid` 自相矛盾，或只能静默丢字段） | **blocking** `export_refund_inconsistent` / `export_refund_combo_overlap` | 否（先修复） | 零文件、`reimportable=false`；① 提示修复退款数据；② 提示先在 App 移除该行组合归属或处理退款后再导出，不静默丢组合键/组名或退款结构、不产出自身触发 `v2_combo_invalid` 的文件；一致且不重叠的退款按 §6 触发 v2 并整组导出 |

   其他预检码（非五类但同表交付）：warning `export_import_key_plaintext_omitted`（旧明文 `import_row_key` 不导出）、warning `export_refund_group_out_of_scope`（父单不在导出范围，整组不导出、不导出孤立子单）、blocking `export_photo_package_v2_required`（未实施 photo-package-v2 时的图片导出）；row 2 的 blocking `export_currency_snapshot_missing`（非主币行缺/不完整原币与汇率快照，`EXPORT_ERR:export_currency_snapshot_missing`，零文件）同样按矩阵交付；row 5② 的 blocking `export_refund_combo_overlap`（`EXPORT_ERR:export_refund_combo_overlap`，零文件，`reimportable=false`，v1/v2/图文包均拦截）按矩阵交付。`is_reimburse != (exported_bx_state != 0)` 或转账/借贷（`is_reimburse != 0 OR bx_state != 0`）（见 §3.1/§6.2）是 v2 触发原因码 `v2_trigger_is_reimburse`，不是阻塞问题。
5. **只读与隐私**：预检不写任何 DB/config/文件；错误/警告/原因码不含名字/备注/路径/订单号；稳定码与 `count` 可进日志，原始行内容不进日志/receipt/响应。

## 影响文件面

- 规范/ADR：新增 `docs/import/standard-ledger-v2.md`（+`.sha256`）、如做图片包新增 `docs/import/photo-package-v2.md`；`docs/adr/README.md` 登记并互引；v1 规范与 `.sha256` 字节不变。
- Storage：`crates/rstar-storage/src/tabular_import.rs`（版本识别/触发/导出/导入校验）、`csvio.rs`、`xlsx_import.rs`、`xlsx_export.rs`、`repo/detail.rs`/`repo/account.rs` 必要时只读兼容；建议新增 `tabular_v2.rs` 承载 v2 解析/映射/重建；新增/复用内部导出前预检 `export_preflight`（供 `csvio`/`xlsx_export` 与图文包导出共用，不入 bridge 公共 API；五类问题矩阵判定+稳定码+`issues`/`v2_reasons` 聚合），不新增外部依赖；`photo_package.rs`/`photo_export_package.rs`（如做 photo-package-v2）；**写入/撤销须覆盖 v2 普通行 `from_src=4` 与退款子单/差额行 `from_src=5` 的 `import_batch_id=batch_id` 及整批软删重算**；测试 `crates/rstar-storage/tests/**`。
- Bridge/App：`crates/rstar-bridge/src/api.rs`（**仅对既有 `CsvExportDto`/`ExportFileDto` 做 §7 所列加法字段，新增小 `ExportIssueDto`，不新增 `export_preflight` 函数**；如暴露图文包字段同理仅加法）、`api_impl/backup.rs`（导出前调用内部预检、blocking 转 `EXPORT_ERR:<code>`、返回响应字段）、FRB 生成物、`jniLibs/*/librstar_bridge.so`、`scripts/native-artifacts.lock`；`app/lib/src/pages/import_export_page.dart`、`app/lib/src/l10n.dart`、`app/lib/src/format.dart`（`EXPORT_ERR:` 前缀映射）、`app/test/**`（v2 提示/触发原因、导出预检警告与阻塞码短句、`EXPORT_ERR:` 映射测试、版本拒绝短句，Item 90 合入后 rebase，不改 90 冻结 key/断言）；`docs/adr/ADR-0089-bridge-contract-cleanup-and-batch-apis.md`（仅 §4 前缀表登记 `EXPORT_ERR:` 一行）。
- 文档/规范：`docs/import/standard-ledger-v2.md` 写清 29 列（含 `是否报销`）与 §7 导出前预检/响应字段/稳定码；`docs/import/import-preflight-and-skip.md` 互引导出预检；`docs/import/import-missing-items.md` 互引（若涉及）；`docs/import/standard-ledger-v1.md` 不改；`docs/history/CHANGELOG.md`；`docs/skills/**`。
- Skill/门禁：`skills/rstar-ledger-converter/scripts/{validate_ledger_table.py,csv_xlsx_convert.py,self_test.py,...}`、`references/**`、`templates/**`、`examples/**`、`test-vectors/**`、`VERSION`/`SKILL.md`；`scripts/check-import-skill.sh`、`scripts/skill-distribution.json`、`docs/skills/**`（版本单一来源、确定性 ZIP、SOURCES/README）。

## 测试与验收

命令与判据（全部合成数据）：

- Rust：`cargo test -p rstar-storage -p rstar-bridge` 全过；收尾 `bash scripts/gate.sh` 退出 0 且尾部 `GATE PASS`（不跳过 Android，除非注明理由）。
- Skill：`py -3 skills/rstar-ledger-converter/scripts/self_test.py --root .` 退出 0 且输出 `self_test (repo): PASS (...)`；解压 Skill 目录 `py -3 scripts/self_test.py --root .` 输出 `self_test (packed): PASS (...)`；`validate_ledger_table.py <v2文件> --ledger-context <ctx> --json` 输出 `ok:true,mode:"strict_context",deliverable:true,total_errors:0`；`bash scripts/check-import-skill.sh`、`python scripts/package_skillhub.py --check` 通过；v1 规范字节/hash 不变。
- App：`flutter analyze` 0 issue、`dart format --set-exit-if-changed` 通过、`flutter test` 全过；模拟器/专用测试机截图放 `drafts/device/item93-*.png`（真机安装另行授权）。

必验场景：

1. **默认 v1**：只含普通支出/收入/转账/借贷（标准分类且角色一致）/预记/外币快照的账本导出仍为 v1；v1 现有全部回归测试、39 validation/82 photo 向量不倒退（新增向量只升不降）。
2. **v2 触发**：分别构造退款（同账户/另一账户/含差额行/多次部分退款/跨月退款）、自定义借贷分类名、借贷/跨币种转账 `target_amount_cents`、组合支付多账户分摊、借贷 `due_date_ms`、`fee_included=1`、规范 `h1:` 导入键、`is_reimburse != (exported_bx_state != 0)` 或转账/借贷 `(is_reimburse != 0 OR bx_state != 0)`（含 `is_reimburse=1 && bx_state=0`、`is_reimburse=0 && bx_state=1`，以及**转账/借贷行 DB `bx_state=1` 或 `2`、`is_reimburse=1` 与 `is_reimburse=0` 两类残留、v1 导出 `报销` 列为空按 0**）的合成账本，导出均为整文件 v2（29 列），响应 `needs_v2=true` 且 `v2_reasons` 含对应原因码（`v2_trigger_is_reimburse`）、报告/页面带「需新版 Rstar」及原因；**转账/借贷 `bx_state=1/2, is_reimburse=1` 用例断言导出整文件 v2、第 29 列写 `是`（`报销` 列仍按 v1 规则留空）、重导后 `is_reimburse=true` 保持、残留 `bx_state` 归一为 0（第 8 列为空）且普通统计/预算排除口径与导出前一致（`repo/detail.rs:139-153`）；`bx_state=1/2, is_reimburse=0` 亦触发 v2、第 29 列写 `否`、重导 `is_reimburse=false` 且 `bx_state=0`**；导出再导入后逐账户余额=期初+净额（逐分）、普通统计/预算净额一致、父—子—差额行时间/账户/带符号金额/备注/父引用一致、`loan_role` 不依赖分类名、`target_amount_cents` 借贷与转账第二端一致、组合组名/成员/金额一致、`due_date_ms`/`fee_included`/`import_row_key` 一致、**`is_reimburse` 原值保持（第 29 列）；非转账/借贷行 `bx_state`（第 8 列）原值保持，转账/借贷行历史残留 `bx_state` 重导归一为 0（第 8 列按 v1 留空）**。
3. **混合内容**：同一文件普通行+退款/组合/新字段行全部按 v2 表头导出；普通行未用新列（`是否报销` 可显式写 `是`/`否`，退款行留空）符合规则；不出现 v1/v2 混合表头。
4. **版本拒绝**：旧 App（当前构建）读 v2 返回 `invalid_header` 且零写入；旧 Skill 校验 v2 非 0 稳定失败；旧 photo-package-v1 校验器读含 v2 ledger 的包拒绝；新 App 读伪造 `#rstar-standard-ledger-v3` 给 `standard_ledger_version_unsupported` +「此文件需新版 Rstar」，不写入。
5. **引用与重复/冲突**：`行键` 重复/缺失/非法、父行键悬空/类型不符、符号错误、累计超父单金额、重复差额行、组合组不一致、**退款父单同时填 `组合组键`（退款组与组合组重叠，`v2_combo_invalid`）**等结构错误一律稳定码整单拒绝零写入、不进入坏行跳过（该码只管导入文件结构；现有 DB 重叠由 §7 预检 `export_refund_combo_overlap` 拦截，见测试 9）；同文件重复 `导入键`（`v2_import_key_duplicate`）或与当前账本 live `(book_id, import_row_key)` 相同/冲突（`import_key_conflict`）默认整单拒绝零写入，不提供跳过/保留为独立行/覆盖；文件指纹仍拦截重复导入（`allow_duplicate` 显式允许）；软删后同键可重导；旧明文键导出不出现在 v2 文件且预检返回 warning `export_import_key_plaintext_omitted`；**退款组/组合组跳过不完整 → `skip_group_incomplete`（见 ADR-0096 测试 6）；合法文件内退款组与组合组互不相交**。
6. **photo-package**：如实施 v2 包，v2 图文包导出→导入往返一致、v1 包继续可用、旧 App/旧 Skill 拒绝 v2 包；未实施则带 v2 内容图片导出被明确阻止（`export_photo_package_v2_required`）/提示，不静默降级。
7. **隐私/安全**：错误、报告、receipt、导出提示/预检 issues 不含原始备注/订单号/路径/名字；恶意 XLSX/超大文件/非法编码仍按 v1 安全限额稳定失败。
8. **批次归属与撤销**：构造含退款父单+退款子单+差额行的 v2 文件导入 → 所有写入行（含 `from_src=5` 退款子单/差额行）均 `import_batch_id=batch_id`；`undo_import_batch(batch_id)` 后该批全部行软删（含子单/差额）、批次 `status=2/deleted=1`、涉及账户余额重算回撤销前基线、零残留；重导同文件幂等（新 `batch_id`、同明细/余额、子单/差额重新归属新批次）。
9. **导出前预检五类矩阵**：分别合成 ① 软删/缺失账户/分类/成员引用 → blocking `EXPORT_ERR:export_ref_deleted`；② 外币行引用停用/已删/3 位小数/`decimals_unknown` 币种 → blocking `EXPORT_ERR:export_currency_unusable`；**②b 导出范围内行 `currency_id != 0 && currency_id != book_currency_id` 但缺 `currency_amount_cents`（NULL）或汇率快照非法/不完整（`currency_rate_x1000 <= 0`/溢出/低于导入校验下限/换算不匹配；`NOT NULL DEFAULT 1000` 故按非法非正值判；不满足 `tabular_import.rs:1361-1372` 外币分支）→ blocking `EXPORT_ERR:export_currency_snapshot_missing`、零文件、`reimportable=false`、提示修正该行币种/快照，不静默降级为主币 identity；分别覆盖「原币金额 NULL」与「有原币金额但汇率非法（如 `currency_rate_x1000 <= 0`）」两组合成行**；③ 非转账行 `group_id=NULL` → blocking `EXPORT_ERR:export_group_missing`；转账残留分类归一 warning；非转账 `category_id=NULL` warning `export_category_missing`；④ 自定义借贷分类 + 显式 `loan_role` → 触发 v2（warning `v2_trigger_loan_role`）且重导余额一致；`loan_role=NULL` 且自定义/仅大类/无小类 → blocking `EXPORT_ERR:export_loan_role_unresolved`；⑤ 父单 `refund_amount_cents` 与有效退款子单合计不一致/孤立子单/重复差额/类型不符 → blocking `EXPORT_ERR:export_refund_inconsistent`，一致退款触发 v2；**⑤b 现有 DB 中某 live 组合成员同时为退款父单/退款组成员（`combo_group_id IS NOT NULL` 或 `combo_name` 非空，且 `refund_amount_cents > 0` 或存在 live `from_src=5` 退款子单/差额引用它；退款金额一致也算）→ blocking `EXPORT_ERR:export_refund_combo_overlap`、零文件、`reimportable=false`、提示移除组合归属或处理退款后再导出；即使该账本其它内容本可导 v1/v2/图文包也一律拦截、不产出会触发 `v2_combo_invalid` 的 v2 或静默丢组合/退款字段；修复（移除组合归属或处理退款）后再导出 v2 成功且重导一致；v2 文件结构负例（退款父单带 `组合组键`）仍由导入/Skill 返 `v2_combo_invalid` 整单拒零写入**；所有 blocking 均零文件、`reimportable=false`、响应/错误不含名字/路径/备注/订单号；warning 允许导出且 `reimportable=true`；修复后重跑预检/导出成功。
10. **导出响应与只读**：v1/v2 导出响应新增 `format_version/needs_v2/v2_reasons/reimportable/issues/issues_truncated` 与实际文件一致（v1 文件无 v2 标记、v2 文件 29 列表头）；无 warning 时 `issues=[]`、`reimportable=true`；预检/阻塞时目录零文件、DB/config 无变化；旧明文键 warning `export_import_key_plaintext_omitted` 且 v2 文件 `导入键` 留空；**非主币缺快照同样零文件并返回 `EXPORT_ERR:export_currency_snapshot_missing`（不进入成功响应；原币金额 NULL 与有原币金额但汇率非法两组均覆盖）**；**组合成员同时有退款的行同样零文件并返回 `EXPORT_ERR:export_refund_combo_overlap`（不进入成功响应、不写 v1/v2/图文包任何文件）**；不新增 `export_preflight` bridge 函数，既有导出函数名/参数兼容；`EXPORT_ERR:` 已登记进 ADR-0089 §4 前缀表且 Dart `errorText`/`userError` 映射测试与中英 l10n 通过；FRB/`.so`/lock 刷新不手改。
11. **is_reimburse 29 列导入/默认/负例**：v2 文件第 29 列 `是否报销` 显式 `是`/`否` 原值写回；空值在 `报销=是`/`否` 下分别得到 `is_reimburse=true/false`；与 `bx_state` 不一致组合（`是` + `报销=否`、`否` + `报销=是`）导入后原值保持；**转账/借贷行第 29 列写 `是`/`否` 可保存 `is_reimburse=true/false`（即使 `报销` 列留空/按 0）；转账/借贷 `bx_state=1/2 && is_reimburse=1` 或 `is_reimburse=0` 的残留导出经第 29 列保留 `is_reimburse`，重导后 `bx_state` 归一 0**；退款子单/退款差额填非空或任意行填非法值 → `v2_is_reimburse_invalid` 整单拒零写入；29 列缺列/多列/错序 → `invalid_header`。

## 备选与代价

- **不升级（维持 v1）**：退款净额/余额、借贷方向余额、双端金额、组合分组、还款日、手续费含额标记、订单号去重会丢或算错，只能靠 `.rstar` 整库备份（整库替换，不能合并到现有账本，见 `crates/rstar-storage/src/backup_package.rs:45-65`、`crates/rstar-bridge/src/api.rs:6233-6272`）。owner 已否决。
- **一律导出 v2**：实现简单，但普通用户也会拿到旧版打不开的文件，违背 owner「平时默认仍导 v1」拍板；否决。
- **原地扩 18 列到 v2（不分版本）**：破坏 v1 冻结规范/旧 Skill/旧 App 兼容与校验；否决。
- **用 JSON/新容器替代 CSV/XLSX**：需要新解析依赖与表格软件不可读，违背仓库不引新依赖与用户可审阅；否决。
- **采用 v2 的代价**：要同步改标准规范、Skill 校验/转换/打包、Storage 导入导出、Bridge/UI 提示与测试；旧版 App/Skill 读不了 v2，用户换机/协作要升级；未知版本需稳定版本码；导出预检需识别触发原因并提示；既有导出响应 DTO 做加法字段（C 级但比新增公共预检 API 小）。相对丢失财务净额/余额，代价可接受。
- **新增公共 `export_preflight` API/独立 DTO（未采用）**：会多一条桥接公共契约与生成物；导出总要与写文件共用同一快照/选择，现有导出调用就地返回加法字段与阻塞错误更小，也不破坏旧调用方。

## 回滚

- 无 DB schema 迁移：v2 使用的字段在 schema v13 已存在（`migrate_v12.rs:77-84`、`migrate_v13.rs:150-180`、`migrate.rs:336-339`；`is_reimburse` 为 `details` 既有列）；已导入的 v2 数据落为普通 `details` 行，旧版本 App 仍可读写，无需数据回滚。
- 功能回滚：回退代码/文档/打包版本即可；回滚后不再产出 v2，默认 v1 导出仍在；已产出的 v2 文件只能由新版读取，旧版明确拒绝（不会损坏数据）。本版不提供对 v2 触发内容强制导 v1 的降级入口；若用户需要可走整库备份。
- 若 `photo-package-v2` 同时上线，回滚后 v1 包继续可用；已生成的 v2 包被旧版拒绝，不静默错导。
