# 源账单格式到 standard-ledger-v1（18 列）映射指南

> 原则：**只写仓库有依据或明确通用的映射规则；未核实的列名标为「常见可能名称/按实际表头识别」，绝不当作已证实导出列，也不编造未出现列**。
> 第三方 App 各版本导出列名与列序可能不同，转换前必须先只读查看用户实际文件的说明段/表头行与前几行样本。
> 凡源文件缺失且无法唯一推断的信息（如目标账户、目标大类、交易对方账户、缺失时间、外币汇率与主币金额），一律列为**待用户确认**，不得臆造或猜默认值。
>
> **转换能力真相**：App 只接收 18 列标准 `standard-ledger-v1` CSV/XLSX 与 `photo-package-v1` 图文包，不做第三方/旧账单直导，不自动建账户/分类/成员；固定适配器（有版本与合成夹具）只服务旧 Rstar CSV 与旧 6 表 XLSX；小星记账先补当前基线依据与合成夹具后再另卡纳入固定适配器（不支持二进制 `.xls`）。9 类第三方来源（微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记）与旧 Rstar 转换一律在转换 Skill 本机离线完成：第三方走「逐表头说明 + mapping 草案 + 用户确认 + 脚本重放」；模型只提草案和问题，不直接生成/交付最终 18 列，不确定即问用户。
>
> **工具边界**：`scripts/csv_xlsx_convert.py` **仅用于在 18 列标准 CSV 与标准 XLSX（工作表名 `账单`）之间无损互转**，不直接解析旧 6 表 XLSX 或第三方格式。旧 Rstar CSV/旧 6 表由固定适配器按版本与合成夹具确定性转换；小星与第三方按表头说明生成 `mapping.draft.json`，用户逐项确认后由本地工具生成 `mapping.confirmed.json`，再由 `safe_convert.py run/verify` 重放；所有校验命令均须带完整严格 `--ledger-context`（以当前脚本与门禁口径为准）。
>
> **账户初始化包不是第三方映射**：`rstar-account-init-v1` 是独立的 9 列账户清单 CSV（账户实体，不是流水表、不导分类/成员/币种/预算，也不走 `rstar-mapping.v1` 或固定适配器）；规范见 [rstar-account-init-v1.md](rstar-account-init-v1.md)，模板 `templates/rstar-account-init-v1.csv`，离线校验用 `scripts/validate_account_init.py <csv> --ledger-context <ctx.json> --json`。不要把它当第三方表头映射，也不要编造卡号、到期日、共享额度组等未支持列；v1 仅支持主币，不新建/更新多币种账户，导出同名阻断（`account_export_duplicate_name`）与顺序导入边界由 App 处理。
>
> 隐私：本文件与同目录示例/夹具/向量只用合成表头与合成值；真实账单原文、真实账户/商户/订单号、个人路径不得进入仓库、示例、草稿或对话。Phase 1 完整边界、规范化与隐私口径见 [import-phase1-semantics.md](import-phase1-semantics.md)。

## 目录

1. [路径与表头规则](#1-路径与表头规则)
2. [Rstar 旧 CSV（v4 / v1 / v2 / v3）](#2-rstar-旧-csvv4--v1--v2--v3)
3. [Rstar 旧 6 表 XLSX（10 列）](#3-rstar-旧-6-表-xlsx10-列)
4. [9 类第三方来源逐表头说明索引](#4-9-类第三方来源逐表头说明索引)

---

## 1. 路径与表头规则

- **固定适配器层**（有版本、有仓库依据、有合成源夹具与期望向量）：只覆盖旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX；小星记账待补依据+夹具后另卡纳入。实际表头必须精确等于该 adapter 版本的期望表头与列序；多列、少列、改名、重排、未知表头直接拒绝（如 `adapter_header_mismatch`/`adapter_missing_header`/`adapter_unexpected_header`），不自动修正，不退到 generic。
- **generic mapping 层**（9 类第三方）：显式允许改名/重排，但必须满足：mapping 的头部哈希等于实际表头；每个目标数据相关列有绑定；每个有数据作用的源列必须被绑定或列入 `ignored_columns` 并说明原因；未绑定但有作用的源列、重复绑定、冲突映射、未知枚举一律拒绝（如 `mapping_header_hash_mismatch`/`mapping_unbound_column`/`mapping_duplicate_target`）。实际表头未出现的列绝不能写入绑定。
- **确认与重放**：模型只生成 `work/receipts/mapping.draft.json`（`status: "draft"`、`confirmations: []`）；用户通过本地向导预览前 20 行、逐列绑定与全部歧义项并逐项确认后，生成 `work/receipts/mapping.confirmed.json`；随后由 `safe_convert.py run/verify` 确定性重放与验收。未确认草案不能当 final 交付；用户未答复时必须暂停，不猜默认。
- 两类的正/负测试向量分开记录；不能把「表头改名/重排」同时写成固定适配器负例和 generic mapping 通过前置条件。
- **账户初始化包不在上述两层内**：`rstar-account-init-v1` 只做账户实体清单（严格 `#rstar-account-init-v1` 标记 + 精确 9 列 `名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产`），没有第三方逐表头 mapping 草案/确认流程；只允许主币、不编造卡号/到期日/共享额度组等未支持列，不使用 `csv_xlsx_convert.py` 改写标记/表头，也不与流水同事务合并导入。

### `rstar-mapping.v1` 草案 / 确认文件 schema（generic mapping）

`mapping.draft.json` 与 `mapping.confirmed.json` 都是严格 UTF-8 JSON（无注释、无重复键、无 `NaN`/`Infinity`），顶层只允许下列字段且全部必需（未知字段报 `mapping_unknown_field`，缺字段报 `mapping_incomplete`）：

| 字段 | 类型/值 | 说明 |
|---|---|---|
| `schema` | `"rstar-mapping.v1"` | 固定 schema；不符报 `mapping_schema_unsupported` |
| `mapping_id` | 非空字符串 | 映射标识（如 `qianji-synthetic-minimal`） |
| `mapping_version` | 正整数 | 映射版本 |
| `status` | `"draft"` 或 `"confirmed"` | 模型草案只能写 `draft`；只有本地向导/用户确认可写 `confirmed` |
| `source_format` | `"csv"` 或 `"xlsx"` | 必须与实际源文件一致，否则 `mapping_source_format_mismatch` |
| `source_header_row` | 正整数 | 真实表头在源文件非空记录中的 1 起始序号；第 1 行是说明段时写 `2`。表头之前的说明段不进入数据行；越界报 `mapping_header_row_out_of_range` |
| `source_header_sha256` | 64 位小写 hex | 选中表头按 `canonical_header_sha256`（UTF-8 文本用 `\x1f` 连接单元格后 SHA-256）的指纹；不符报 `mapping_header_hash_mismatch` |
| `source_file_sha256` | 64 位小写 hex | 源文件原始字节 SHA-256；不符报 `mapping_source_mismatch` |
| `context_sha256` | 64 位小写 hex | 严格 `rstar-book-context.v1` 文件原始字节 SHA-256；不符报 `mapping_context_mismatch` |
| `target_columns` | 对象，恰好 18 个标准列键 | 每个目标列 → 实际源列名或 `null`。`类型`/`日期`/`大类`/`金额`/`账户` 每个必须绑定源列或在 `constants` 中给出已确认常量；不得把源表头未出现的列写进来；同一源列不能绑定到多个目标；源文件每个列必须恰好绑定或列入 `ignored_columns`，否则 `mapping_unbound_column` / `mapping_duplicate_target` |
| `constants` | 对象（可为 `{}`） | 目标标准列 → 非空常量字符串，用于源文件没有该列而用户已确认统一取值的场景（如无分类列的第三方账单统一 `大类`/`小类`、无账户列时用户指定的固定 `账户`）。不能与同一目标的 `target_columns` 非空绑定同时出现；常量不经过 `enums`，但 `日期`/`金额` 仍按策略校验 |
| `ignored_columns` | 数组，每项 `{column, reason}` | `column` 必须存在于实际表头且不可与绑定列重叠；`reason` 非空；未绑定/未忽略列拒绝 |
| `enums` | 对象 | 目标列 → `{源值字符串: 目标值字符串}` 的显式值映射；非空源值不在表内报 `mapping_unknown_enum`；`""` 可映射空值（缺省为空串）；禁止模糊/猜测性映射 |
| `amount_strategy` | 对象 | `mode` 为 `"direct"`（金额列已是非负定点十进制，方向来自 `enums` 等）或 `"signed"`（金额前导 `-`/`+` 决定类型，`negative_type` 默认 `支出`、`positive_type` 默认 `收入`，须为合法标准类型）。可选 `strip_symbols`（短非空字符串数组，从金额首尾循环去除，如 `["¥","￥"]`）与 `strip_thousands`（布尔，去除半角逗号千分位），均为显式用户确认的清洗规则，不自动猜符号/千分位；`strip_thousands` 只去除合法分组（整数部分无逗号或 `1,234,567` 这类 `\d{1,3}(,\d{3})+`，可带正负号与小数），`1,23`/`12,34.56`/`1,2,3` 等非法分组保留原样并交严格校验报 `amount_invalid` 或确定性确认，不静默拼数。清洗前会先把全角 ASCII 数字/标点/正负号规范为半角，输出仍由严格校验保证 v1 定点 ASCII 文本 |
| `date_strategy` | 对象 | `{"mode":"standard"}` 原样交标准校验（`YYYY-MM-DD HH:MM[:SS]`）；`{"mode":"strptime","format":"..."}` 按 Python `strptime` 解析后输出 `YYYY-MM-DD HH:MM:SS`；`{"mode":"auto"}` 识别常见无歧义格式（`YYYY-MM-DD HH:MM[:SS]`、`YYYY/M/D H:MM`、`YYYY年M月D日 H时MM分`、紧凑 `YYYYMMDDHHMMSS` 等）并规范化，缺时间/日序歧义直接报 `needs_user_confirmation`（不猜 `00:00:00`）；任何缺时间补 `00:00:00` 等隐含默认必须作为歧义项经用户确认。XLSX 日期样式数值日期在读取层按工作簿 1900/1904 规则转为同一文本（不写 `1900-02-29` 假闰日，越界报 `invalid_date`） |
| `exclude_rules` | 数组，每项 `{column, equals, reason}` | 单元格去空白后与 `equals` 精确相等即排除（在枚举/金额/日期处理前判定，首条命中生效）；`reason` 只能是固定枚举 `closed_order`/`failed_order`/`system_row`/`refund`/`neutral`/`duplicate`/`user_excluded`，否则 `unknown_exclude_reason`；排除行计入 receipt 的 `excluded` 与行数守恒 |
| `ambiguities` | 数组，每项 `{id, topic, question, candidates, draft_choice}` | `id` 唯一非空；`topic`/`question` 非空；`candidates` 非空、元素非空且不重复；`draft_choice` 必须属于 `candidates`。`draft_choice` 表示**本草案规则已实际实现的那个候选**（见下）；缺少确认解决记录报 `mapping_ambiguity_unconfirmed` |
| `confirmations` | 数组 | `draft` 必须为 `[]`（模型不得写确认记录）；`confirmed` 非空，详见下 |

确认记录 `confirmations` 每项恰好包含：`confirmed_by`（非空字符串，如 `local_user`）、`method`（`"interactive_confirm"` 为本地向导生成；`"manual_edit"` 仅用于用户本人手工编辑确认文件）、`draft_mapping_sha256`（把 mapping 中除 `status` 与 `confirmations` 外的字段按 `sort_keys=True, separators=(",",":"), ensure_ascii=False` 规范化后的 SHA-256）、`source_file_sha256`、`source_header_sha256`、`context_sha256`、`ambiguity_resolutions`（数组，每项 `{id, choice}`，必须覆盖全部 `ambiguities` 的每个 `id` 恰好一次，`choice` 属于该歧义 `candidates`，且必须等于该草案已实现的 `draft_choice`）。确认记录哈希与当前 mapping/源/context 任一不符分别报 `mapping_confirmation_mismatch`/`mapping_source_mismatch`/`mapping_header_hash_mismatch`/`mapping_context_mismatch`；选择与 `draft_choice` 不同的候选不是静默改规则，而是要求改草案重来（向导报 `mapping_ambiguity_requires_new_draft`，不写 confirmed）。

**两段确认流程（不能跳步）**：

1. 模型/人只生成 `mapping.draft.json`（`status: "draft"`、`confirmations: []`），并列出全部歧义项及候选项；不得代写 `confirmed` 或 `confirmations`。
2. 本地只读预览（不写任何文件）：`python3 scripts/safe_convert.py preview --source <源文件> --mapping <mapping.draft.json> --context <严格 context>`；输出逐列绑定、`ignored_columns`、**全部歧义项与候选**、源前 20 行、映射后前 20 行、排除摘要。
3. 本地交互确认（默认必须由用户逐项选择每个歧义候选并最后输入字面量 `CONFIRM`）：`python3 scripts/safe_convert.py confirm --source <源文件> --mapping <mapping.draft.json> --context <严格 context> --out <mapping.confirmed.json>`。脚本不接受 `--yes` 一类绕过参数；非交互测试可用管道向 stdin 逐项输入候选编号/文本和最后的 `CONFIRM`；任一项中止/输入结束/不一致都不写 confirmed。确认成功写出带 `confirmations`（确认回执与输入哈希）的 `mapping.confirmed.json`。
4. 只有 `status: "confirmed"` 且确认记录/歧义解决齐全的 mapping 才能执行 `safe_convert.py run` 与 `safe_convert.py verify`；`run` 先做严格 context 转换与校验，再在 `work/receipts/<run-id>/` 写 mapping/context 快照与 receipt；`verify` 从原始源+mapping+context 重新计算输出并逐字节/逐字段核对 receipt，不信任 receipt 里的哈希声明。
5. 任何不确定项（金额方向/符号/多币种、日期列/缺时间/时区、状态跳过/退款分账/中性/合并/重复、分类与账户/会员映射、手续费/优惠口径等）没有用户答复时必须停在 `draft` 并继续问用户，不能编造列或猜默认。

### 导入规范化、解析限额与缺失项清单（Skill 侧）

完整 Phase 1 边界、金额/日期清洗、限额/恶意表格与隐私口径见 [import-phase1-semantics.md](import-phase1-semantics.md)；v2 版本识别、29 列、退款/借贷/组合与 `h1:` 规则见 [standard-ledger-v2.md](standard-ledger-v2.md)。以下均为转换 Skill 本机离线处理口径，不表示 App 直接解析第三方/旧格式，也不表示 App 支持数值日期或当前 App 已支持 v2 导入导出。

- **编码白名单**：CSV 只接受 UTF-8（可带 BOM）或 GB18030/GBK（严格解码，覆盖 GBK）；非法字节报 `invalid_utf8`（不静默替换、不忽略），UTF-16/UTF-32 BOM 报 `unsupported_encoding` 并提示本地另存为 UTF-8，NUL 报 `invalid_char`；输出始终为标准 UTF-8/BOM LF（CSV）或最小 OOXML（XLSX）。
- **金额清洗与歧义**：仅按用户已确认的 `amount_strategy` 清洗：先把全角 ASCII 数字/标点/正负号与表意空格规范为半角，再按显式 `strip_symbols` 去首尾币种符号（如 `￥`/`$`）、按 `strip_thousands` 只去合法千分位分组（整数部分无逗号或 `\d{1,3}(,\d{3})+`，可带正负号与小数）；不自动猜符号/千分位/方向。正负号只识别首字符 `-`/`+`，尾随正负号（如 `12.34-`）与未确认符号保留原样交严格校验报 `amount_invalid`；`1,23`、`12,34.56`、`1,2,3`、`1,234,56`、多点或科学计数等非法值同样保留并报 `amount_invalid`。金额方向/符号/多币种/原币金额等不确定项必须列入 mapping `ambiguities` 并由用户逐项确认（未确认不得 `run`/`verify`）；旧格式适配器遇负号/缺时间等报 `needs_user_confirmation`，均不静默改数或猜默认。
- **源解析限额**：CSV/XLSX 文件 ≤64 MiB（`file_too_large`）、数据行 ≤50,000（`too_many_rows`）、单字段/单元格 ≤1 MiB UTF-8 字节（`field_too_large`）、单行 ≤4 MiB（`row_too_large`；CSV 按含逗号、引号、字段与行结束符的原始 UTF-8 记录字节计长，XLSX 按单元格文本合计）；CSV 单条记录字段数 >`MAX_COLS_SCAN`(256) 报 `too_many_columns`（在展开巨型字段列表前拒绝），XLSX 单元格列索引达到扫描上限报 `invalid_xlsx`；XLSX ZIP 条目 ≤256（`xlsx_too_many_entries`）、单 XML 条目 ≤16 MiB（`xml_entry_too_large`）、累计解压 XML ≤48 MiB（`xlsx_too_large`）。
- **加密/恶意表格与公式样文本**：OLE/加密二进制工作簿报 `encrypted_file`，加密 ZIP 条目报 `encrypted_zip`；拒绝 DTD/ENTITY（`xml_dtd_forbidden`）、路径穿越/反斜杠（`unsafe_zip_path`）、符号链接/异常条目（`unsafe_zip_entry`）、重复条目（`duplicate_zip_entry`）、非存储/Deflate 压缩（`unsupported_compression`）、公式单元格 `<f>`（`formula_not_allowed`）与外部关系/外链部件（`external_link_forbidden`）；不执行公式、不解析外链。以 `= + - @` 开头的普通文本字段按文本保存与校验、XLSX 写文本单元格而非 `<f>` 公式，CSV/XLSX 往返保持原值；v1 输出固定 18 列，不含 `h1:`。
- **v1/v2 识别与转换边界**：`validate_ledger_table.py` 按首条非空记录识别 v1 18 列或 v2 标记 `#rstar-standard-ledger-v2` + 精确 29 列（`standard-ledger-v2`），其他 `#rstar-standard-ledger-` 未知版本报 `standard_ledger_version_unsupported`，其它为 `invalid_header`；v2 需完整严格 `--ledger-context`，按稳定码脱敏返回，重复/冲突与结构错误默认整单拒绝。`csv_xlsx_convert.py` 对 v2 无损互转保留标记、29 列与 `h1:`，v1 输出只有 18 列。固定适配器、`safe_convert.py`、`missing-items` 只输出 v1 18 列（不生成 `h1:`，v2 不是固定适配器或 mapping 流水线的输出）；`h1:` 生成/校验/文件内重复报告由 `scripts/import_key.py` 与 v2 校验器提供，只读文件、不导出 App 账本、不写 App 数据库。`photo-package-v1` 只接受 v1 账单，遇到 v2 明确拒绝。
- **日期文本与数值日期（Skill 侧）**：常见无歧义文本日期（`YYYY-MM-DD HH:MM[:SS]`、`YYYY/M/D H:MM`、点分/中文日期、紧凑 `YYYYMMDDHHMMSS` 等，含全角数字/标点）规范化为 `YYYY-MM-DD HH:MM:SS`；缺时间或日序/年序歧义（如仅日期 `2026-08-15`、`2026-02-30`、`2024-02-29`、`15-08-2026`）报 `needs_user_confirmation`，不猜 `00:00:00`；带时间或非歧义格式再校验日历/时间，如 `2026-02-30 10:00` 报 `invalid_date`、带时间的合法闰日 `2024-02-29 10:00` 可用。XLSX 日期样式（内置日期格式 ID 或自定义日期格式码）数值单元格按工作簿 1900/1904 规则精确转为同一文本：1900 规则序列 `0`→`1899-12-31 00:00:00`、`1`→`1900-01-01 00:00:00`，1904 规则序列 `0`→`1904-01-01 00:00:00`、`1`→`1904-01-02 00:00:00`；1900 假闰日序列 60、负值、越界报 `invalid_date`；小数秒用精确十进制定点/整数运算 half-up 舍入到秒（可跨秒进位），按本地墙上时间输出、不做时区换算；非日期样式数字保持原十进制文本。以上仅发生在转换 Skill 侧，**App 不解析数值日期**，遇数值日期提示「日期列需为文本」，请先由本地转成文本后再导入。
- **缺失项/建项清单（本地只读辅助）**：`safe_convert.py missing-items --source <源> --mapping <draft-or-confirmed.json> --context <严格 ctx> [--out <本地 json>]` 复用 mapping 清洗规则但不做缺失引用整单拒绝，输出确定性 `rstar-missing-items.v1` JSON（最多 200 项，`missing_items_truncated` 标记超限），字段含 `kind`（`account`/`group`/`category`/`member`/`currency`）、`name`、`detail_type`、`parent_group_name`、`ambiguous`、`candidates`、`name_conflict`、`conflicting_parent_groups`、`suggested_actions`、`create_defaults`、`reference_count`、`referenced_rows`。行级判定与 `validate_table` 对齐：仅按无其他行级错误的有效行计算，缺账户/大类/小类/成员与受支持但未在 context 配置（或已删）的币种列入清单；坏日期/坏金额/未知枚举、外币快照缺原币金额或汇率、汇率不合法、停用或小数位不支持的币种、以及不受支持的未知币种（如 `ZZZ`）等整行跳过，其缺项不列出；context 有重名引用时输出 `ambiguous:true` 与按出现次数列出的 `candidates`（context 仅携带名称，无实体 id），跨父组同名小类标 `name_conflict`；借贷行带 `借贷对方` 而 strict context 缺 `members` 键时按严格 context 报 `context_incomplete`；币种只建议 `map_existing`。该命令只输出清单、不自动建项、不写 App 数据库/账本；固定适配器、`safe_convert.py`、`missing-items` 与 v1 输出不承载 `h1:` 或重复/冲突报告（v2 `h1:` 生成/校验/文件内重复报告由 `scripts/import_key.py` 与 v2 校验器提供，仅文件级只读）。缺项名称仅出现在显式本地清单 JSON 中，不进入错误 JSON、receipt 或日志；`--out` 时 stdout 仅输出 `ok`/`mode`/`deliverable`/`command`/`total_errors`/`missing_item_count`/`missing_items_truncated`/`output_sha256` 等状态与计数摘要。
- **错误/回执/报告脱敏**：校验错误、报告与缺失项摘要只给稳定码、行号/列名与脱敏说明；不回显源原文、备注、逐行金额、账户/卡号、订单号、名称或绝对路径，也不回显损坏的 `img_json` 原文。receipt 不回显源原文、备注、逐行金额、账户/卡号、订单号、名称、绝对路径或损坏 `img_json`，但按设计含行数、排除计数与 `total_amount_cents` 总金额等聚合摘要，分享前请自行脱敏。Skill 脚本仅在本机离线运行（零联网、零第三方依赖、零子进程、只读源文件、不回写源文件），不上传任何用户数据；模型只提草案/问题，不直接写最终结果，用户本地逐项确认后由确定性脚本重放。合成编码/日期/金额/限额向量见 [test-vectors/import-normalization-cases.json](../test-vectors/import-normalization-cases.json) 与 [test-vectors/import-vectors-cases.json](../test-vectors/import-vectors-cases.json)。

**合成正例/向量**：[examples/third-party-synthetic/qianji.mapping.draft.json](../examples/third-party-synthetic/qianji.mapping.draft.json) 对应钱迹合成夹具 `qianji.csv` 与 `examples/sample-ledger-context.json`（`source_header_row: 2`、5 个歧义项、逐项确认后才 run/verify）；完整正负样本清单见 [test-vectors/mapping-cases.json](../test-vectors/mapping-cases.json)。

> 9 类来源文档（`references/third-party-headers/*.md`）中的“mapping 草案示例”表格与 `test-vectors/third-party-header-cases.json` 的 `bindings`/`ignored_columns`/`must_confirm` 是可读草案说明；真正交给脚本的每个 mapping 必须符合上述 `rstar-mapping.v1` 字段，且每个实际源表头列恰好绑定一次或列入 `ignored_columns` 并写理由。银行对账单向量的 `币种` 只作绑定候选，不再同时列入 `ignored_columns`。

---

## 2. Rstar 旧 CSV（v4 / v1 / v2 / v3）

固定适配器：`scripts/convert_rstar_legacy_csv.py`（共享引擎 `scripts/convert_legacy_common.py`）；`adapter_id: legacy-rstar-csv`、`adapter_version: 1.0.0`。只读取 `.csv` 源字节，必须带严格 `rstar-book-context.v1`（`--context`），输出只写冻结 `standard-ledger-v1` 的 18 列 CSV/XLSX，不写 v2 导入键、`h1:` 或任何内部列。

历史格式依据：ADR-0081 §12/§13 的旧格式记录与 `crates/rstar-storage/tests/s59_v12.rs` 的旧表头断言；当前基线 `crates/rstar-storage/src/csvio.rs` 已改为仅标准 18 列统一导入导出，不再兼容旧版 v1/v2/v3/v4，旧迁移导入器也不再是依据。合成源与逐字节期望输出在 [examples/legacy-fixtures/](../examples/legacy-fixtures/)，正/负向量与 header fingerprint 见 [test-vectors/legacy-adapter-cases.json](../test-vectors/legacy-adapter-cases.json)。

| 版本 | 精确表头（列序固定） | `canonical_header_sha256` | 非空时须确认忽略的旧列 |
|---|---|---|---|
| v4 | `类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,币种,基准金额,原币金额,汇率x1000` | `4977f2e7f13f0177fed63b11bbfbdec621ece6d8f132d52dac6c68a41d39a387` | `图片` |
| v1 | `类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家` | `d87846b675bdc741adf7888836c02c34eb2493b812cb847595e3e5140724a17f` | `图片,角色,标签,商家` |
| v2 | `类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家,基准金额,原币金额,汇率x1000` | `3513a94134704d2e6af07b44744e4c2962de5471b6cba8bcf2884bb05da0e3ff` | `图片,角色,标签,商家` |
| v3 | `类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种代码,商家,基准金额,原币金额,汇率e8,汇率日期,汇率来源` | `edfa0ffe21c1cc1b7cae983a3b98a5fee3f49800043f7d20a8b01c745a258964` | `图片,角色,标签,商家,汇率日期,汇率来源` |

- **精确匹配拒绝**：表头必须精确等于上表某版本且指纹一致；多列、少列、改名、重排或未知表头分别报 `adapter_unexpected_header`/`adapter_missing_header`/`adapter_header_mismatch`/`adapter_unknown_version`，不自动修正，不退到 generic mapping。`--version` 与源表头不符报 `adapter_header_mismatch`，未知版本报 `adapter_unknown_version`。
- **逐行数据约束**：每行必须与表头等宽（`column_count_mismatch`）；按 UTF-8（可带 BOM）/GB18030/GBK 白名单严格解码、无 NUL、无引号损坏（`invalid_csv`/`invalid_utf8`/`unsupported_encoding`/`invalid_char`），并受 64 MiB 文件、1 MiB 字段、4 MiB 行、50,000 数据行限额（`file_too_large`/`field_too_large`/`row_too_large`/`too_many_rows`）。

映射到 18 列标准表：

| 旧列 | 目标列 | 转换规则 |
|---|---|---|
| `类型` | 1 `类型` | 保留 `支出`/`收入`/`转账`/`借贷`/`应付款`/`应收款`；`系统` 行不导入，计入源行排除 `reason=system_row`。退款子单/差额行在备注出现 `退款`/`退回`/`退单`/`差额`/`冲销`/`refund` 时不得静默当普通收支导入：必须逐行确认跳过（`reason=refund`）或用户确认不是退款后保留。 |
| `日期` | 2 `日期` | 保留/规范化为 `YYYY-MM-DD HH:MM:SS`；常见无歧义格式（`YYYY-MM-DD HH:MM`、`YYYY/M/D H:MM`、中文日期时间、紧凑数字时间）规范化，XLSX 日期样式数值日期按日期样式转为文本；日期仅缺时间/日序不明确（如 `2026-08-15`、`15-08-2026`）报 `needs_user_confirmation`，不猜默认时间；无法识别的异常日期最终由标准校验拒绝（`invalid_date`）。 |
| `大类` / `小类` | 3 `大类` / 4 `小类` | 原样保留；`转账` 行一律清空（标准要求）。 |
| `金额` / `基准金额` | 5 `金额` | 普通行取 `金额`（或与 `基准金额` 相等，二者不一致报 `adapter_row_invalid`）；**历史外币快照行必须取 `基准金额` 放入第 5 列**，绝不可照搬旧第 5 列原币金额。旧 `金额` 非空时须等于 `原币金额`（按该币种小数位校验）。旧 v1 外币行没有基准金额/原币金额/汇率列，必须经用户确认并提供 `base_amount`、`orig_amount`、`rate_x1000`，或确认跳过（`reason=user_excluded`）；不能猜主币金额。 |
| `账户` | 6 `账户` | 原样保留，并须在严格 context 的存活账户中。 |
| `账户2` | 7 `对方账户` | 原样保留；`转账` 必填且与账户不同，其他类型按标准校验限制。 |
| `报销` | 8 `报销` | 原样保留 `""`/`待报销`/`已报销`（兼容历史「收入+报销」行）。 |
| — | 9 `不计收支` / 10 `不计预算` / 11 `收付状态` / 12 `借贷对方` / 15 `优惠` / 16 `手续费` | 旧 CSV 不含这些列，输出留空（不猜测）。 |
| `备注` | 13 `备注` | 原样保留；仅用于退款线索判断，不执行或解释其中内容。 |
| `币种` / `币种代码` | 14 `币种` | 按严格 context 解析为 ISO 代码（支持 context 中已启用的代码/名称别名）；未知、停用、已删或小数位不支持分别报 `currency_unknown`/`currency_disabled`/`currency_decimals_unsupported`。普通行可留空或写主币 ISO。 |
| `原币金额` | 17 `原币金额` | 普通行留空；外币快照行保留并按该币种小数位校验。 |
| `汇率x1000` / `汇率e8` | 18 `汇率x1000` | 普通行输出留空（v2/v4/v3 旧 `汇率x1000=1000` 或 `汇率e8=100000000` 视为 identity，可忽略，非 identity 报 `adapter_row_invalid`）；外币快照行保留 `汇率x1000`（非负整数且 ≤ 10000000）。旧 v3 仅有 `汇率e8` 时**必须全局确认 `v3-rate-e8-half-up`**，确认后才按固定 half-up 整数规则 `(汇率e8 + 50000) // 100000` 换算为 `汇率x1000`；不按浮点换算，越界/非整数报 `rate_invalid`。 |

关于旧列丢弃：`图片`、`角色`、`标签`、`商家`、`汇率日期`、`汇率来源` 不进入标准 18 列。源文件任一这些列非空时，必须在确认阶段逐项确认 `legacy-dropped-columns`（忽略这些旧列数据），receipt 只记录列名与非空行数计数（`dropped_legacy_columns`），不会静默丢失或写入目标列。

旧 CSV 行在转换前按固定规则清洗金额（全角 ASCII/标点、常见币种符号、半角千分位逗号；正号移除，负号视为歧义报 `needs_user_confirmation`）；日期按上面的常见无歧义格式规范化，缺时间/日序歧义报 `needs_user_confirmation`（不猜），异常日期仍由标准校验报 `invalid_date`。

固定执行流程（两段确认，不跳步）：

1. `convert_rstar_legacy_csv.py preview --source <旧.csv> --context <book-context.v1.json> [--version v4|v1|v2|v3]`：只读打印 format/version/header fingerprint/source hash/context hash/数据行数/全部待确认项（id、问题、候选）与源行样本；不写文件。
2. `convert_rstar_legacy_csv.py confirm --source ... --context ... --out <confirmed.json> [--version ...]`：仅交互确认；逐项输入候选编号或精确文本，需要数值的项逐字段输入（v1 外币行提供 base/orig/rate；v3 确认 half-up 规则；退款线索/旧列按候选选择），全部解决后还必须输入字面量 `CONFIRM`，才会原子写出 `rstar-adapter-confirmation.v1` 确认文件（含 adapter_id/version、source_version、header_sha256、source_file_sha256、context_sha256、draft_plan_sha256 与全部 resolutions）。任一项取消/非法/提前结束/最终非 `CONFIRM` 都不写确认文件。不接受 `--yes`、不自动确认。
3. `convert_rstar_legacy_csv.py run --source ... --confirmed <confirmed.json> --context ... --out <out.csv|out.xlsx> [--receipt-dir <dir>]`：重新读取源/context/确认文件，校验全部哈希、版本、确认项覆盖与选择合法性后确定性转换、做严格 18 列校验；输出字节按 UTF-8 BOM + LF（CSV）或最小 OOXML 单表 `账单`（XLSX）生成。成功后原子发布输出，并在 `receipt-dir`（默认 `work/receipts`）的 `<run-id>/` 下写 `rstar-adapter-receipt.v1.json`、确认快照与 context 快照；失败不留下最终输出或新 receipt（仅有已清理的暂存/半成品）。旧源文件只读，不改写。
4. `convert_rstar_legacy_csv.py verify --source ... --confirmed ... --context ... --artifact <out.csv|out.xlsx> [--receipt-dir <dir>]`：从原始源、确认文件与严格 context 重新完整计算并逐字节比较 artifact、确认快照、context 快照和 receipt 字节，不信任 receipt 字段；任何哈希/字节不符或缺失报 `artifact_mismatch`/`receipt_mismatch`/`receipt_snapshot_mismatch`/`receipt_missing`。

---

## 3. Rstar 旧 6 表 XLSX（10 列）

固定适配器：`scripts/convert_rstar_legacy_xlsx.py`（共享引擎同上）；`adapter_id: legacy-rstar-6sheet-xlsx`、`adapter_version: 1.0.0`、`source_version: 6sheet`。只读取 `.xlsx` 源字节并需要严格 `rstar-book-context.v1`；`.xls` 明确不支持，报 `adapter_unsupported_xls`（不会读取二进制 `.xls` 内容）；其他扩展名报 `unsupported_extension`。输出同样只有标准 18 列 CSV/XLSX，不含 v2 导入键等内部列。

历史格式依据：ADR-0081 §12 的旧 10 列记录与 [examples/legacy-fixtures/](../examples/legacy-fixtures/) 的合成 6 表源/期望输出；当前基线 `crates/rstar-storage/src/xlsx_export.rs` 已改写为标准单表 `账单` 18 列导出，旧 `xxjz_import/` 已删除，二者都不能当作旧 6 表当前实现证据。正/负向量见 [test-vectors/legacy-adapter-cases.json](../test-vectors/legacy-adapter-cases.json)。

旧格式必须包含且仅包含 6 张工作表：`支出`、`收入`、`转账`、`借贷`、`应付`、`应收`；每张表前 10 列表头必须精确为：

`日期,金额,一级分类,二级分类,账户,对方账户,备注,报销,不计收支,收付`

其 `canonical_header_sha256` 为 `8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad`。缺表报 `adapter_missing_sheet`，多表报 `adapter_unexpected_sheet`，重名表报 `adapter_duplicate_sheet`，表头少列/多列/改名/指纹不符报 `adapter_missing_header`/`adapter_unexpected_header`/`adapter_header_mismatch`；数据行超过 10 列报 `column_count_mismatch`。

安全与结构拒绝（只解析字符串与数值，不执行源内容）：工作表任意单元格含 `<f>` 公式报 `adapter_formula_not_allowed`；XML 含 DTD/ENTITY 报 `xml_dtd_forbidden`；ZIP 路径穿越/反斜杠报 `unsafe_zip_path`；符号链接条目报 `unsafe_zip_entry`、外链部件/外部关系报 `external_link_forbidden`；单 XML >16 MiB 报 `xml_entry_too_large`、累计 XML >48 MiB 报 `xlsx_too_large`、ZIP >64 MiB 报 `file_too_large`；ZIP 条目 >256 报 `adapter_xlsx_too_many_entries`、重名条目报 `adapter_xlsx_duplicate_entry`、加密条目报 `adapter_xlsx_encrypted`、非存储/Deflate 压缩报 `adapter_xlsx_unsupported_compression`；单单元格 >1 MiB 报 `field_too_large`、单行 >4 MiB 报 `row_too_large`；非法 ZIP/XML 结构报 `invalid_xlsx`；最多 50,000 数据行（`too_many_rows`）。日期样式数值日期按工作簿日期规则转为文本；缺时间/日序歧义报 `needs_user_confirmation`；金额按旧 6 表固定规则清洗全角/币种符号/千分位（负号为歧义报 `needs_user_confirmation`）。

合并映射到单表 `账单`（18 列），输出按固定表序 `支出 → 收入 → 转账 → 借贷 → 应付 → 应收` 逐工作单元（receipt `work_units` 为每表一项）确定性生成：

| 工作表名 | 第 1 列 `类型` | 第 11 列 `收付状态` |
|---|---|---|
| `支出` | `支出` | 留空 |
| `收入` | `收入` | 留空 |
| `转账` | `转账` | 留空 |
| `借贷` | `借贷` | 留空 |
| `应付` | `应付款` | 保留 `未付`/`已付` |
| `应收` | `应收款` | 保留 `未付`/`已付` |

其余列映射：`日期`→2（常见无歧义日期规范化，XLSX 日期样式数值日期转文本；缺时间/日序歧义报 `needs_user_confirmation`，异常由标准校验拒绝）、`一级分类`→3、`二级分类`→4（`转账` 行清空大类/小类）、`金额`→5（清洗全角/币种符号/千分位，负号报 `needs_user_confirmation`）、`账户`→6、`对方账户`→7、`报销`→8、`不计收支`→9、`备注`→13；非 `应付`/`应收` 工作表的旧 `收付` 列不进入输出（忽略且第 11 列留空）；旧 6 表不含 `不计预算`/`借贷对方`/`币种`/`优惠`/`手续费`/`原币金额`/`汇率x1000`，输出一律留空，不凭空白猜外币或主币。备注含 `退款`/`退回`/`退单`/`差额`/`冲销`/`refund` 线索的行与 CSV 一样必须逐行确认跳过（`reason=refund`）或保留为普通收支，不能静默导入；排除项计入对应 sheet 工作单元的行数守恒。全套 10 列均已映射，无旧列丢弃确认项；receipt `dropped_legacy_columns` 为 `[]`。

CLI 子命令、两段确认与确认文件 schema、原子发布、receipt 快照与 `verify` 重算字节校验均与 §2 相同，只是脚本为 `convert_rstar_legacy_xlsx.py`，且 `confirm` 的输入项仅为表内退款线索（若有）与最终 `CONFIRM`；无确认项时仍必须输入 `CONFIRM`，不存在 `--yes` 或自动确认开关。

> 小星记账：当前不建立固定适配器；其旧 6 表名称/列名仅作 `references/third-party-headers/xiaoxing.md` 的只读识别与 mapping 草案参考，待补齐当前基线证据与合成夹具后另卡纳入固定适配器。`.xls` 明确不支持。9 类第三方来源仍走本文 §4 的逐表头说明 + mapping 草案 + 用户确认 + `safe_convert.py` 重放路径。

---

## 4. 9 类第三方来源逐表头说明索引

第三方来源不是自动解析承诺，统一按 [references/third-party-headers/README.md](third-party-headers/README.md) 的「只读识别 → 逐列绑定草案 → 歧义问用户 → 用户确认后脚本重放」执行；每类均含导出形态、逐表头清单（原列名/含义/别名/单元格格式/约束/过滤与退款等底线）、问用户话术、mapping 草案示例与合成夹具/向量：

1. [微信支付](third-party-headers/wechat-pay.md)
2. [支付宝](third-party-headers/alipay.md)
3. [美团](third-party-headers/meituan.md)
4. [京东](third-party-headers/jd.md)
5. [银行对账单](third-party-headers/bank-statement.md)
6. [小星记账](third-party-headers/xiaoxing.md)（旧 6 表列名只作识别参考；当前基线待补依据+夹具，不支持 `.xls`）
7. [钱迹](third-party-headers/qianji.md)
8. [鲨鱼记账](third-party-headers/shayu.md)
9. [随手记](third-party-headers/shouji.md)

第三方说明中标注「常见可能名称/按实际表头识别」的列名都不是已证实导出列；只能按用户实际文件逐列核对，源文件没有出现的列不得写入 mapping，歧义金额/日期/账户/分类/状态/退款/币种必须暂停问用户。
