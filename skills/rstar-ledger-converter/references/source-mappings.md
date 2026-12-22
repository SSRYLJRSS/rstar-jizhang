# 源账单格式到 standard-ledger-v1（18 列）映射指南

> 原则：**只写仓库有依据或明确通用的映射规则；未核实的列名标为「常见可能名称/按实际表头识别」，绝不当作已证实导出列，也不编造未出现列**。
> 第三方 App 各版本导出列名与列序可能不同，转换前必须先只读查看用户实际文件的说明段/表头行与前几行样本。
> 凡源文件缺失且无法唯一推断的信息（如目标账户、目标大类、交易对方账户、缺失时间、外币汇率与主币金额），一律列为**待用户确认**，不得臆造或猜默认值。
>
> **转换能力真相**：固定适配器（有版本与合成夹具）只服务旧 Rstar CSV 与旧 6 表 XLSX；小星记账先补当前基线依据与合成夹具后再另卡纳入固定适配器（不支持二进制 `.xls`）。9 类第三方来源（微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记）走「逐表头说明 + mapping 草案 + 用户确认 + 脚本重放」；模型只提草案和问题，不直接生成/交付最终 18 列，不确定即问用户；App 不做第三方直导。
>
> **工具边界**：`scripts/csv_xlsx_convert.py` **仅用于在 18 列标准 CSV 与标准 XLSX（工作表名 `账单`）之间无损互转**，不直接解析旧 6 表 XLSX 或第三方格式。旧 Rstar CSV/旧 6 表由固定适配器按版本与合成夹具确定性转换；小星与第三方按表头说明生成 `mapping.draft.json`，用户逐项确认后由本地工具生成 `mapping.confirmed.json`，再由 `safe_convert.py run/verify` 重放；所有校验命令均须带完整严格 `--ledger-context`（以当前脚本与门禁口径为准）。
>
> 隐私：本文件与同目录示例/夹具/向量只用合成表头与合成值；真实账单原文、真实账户/商户/订单号、个人路径不得进入仓库、示例、草稿或对话。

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
| `amount_strategy` | 对象 | `mode` 为 `"direct"`（金额列已是非负定点十进制，方向来自 `enums` 等）或 `"signed"`（金额前导 `-`/`+` 决定类型，`negative_type` 默认 `支出`、`positive_type` 默认 `收入`，须为合法标准类型）。可选 `strip_symbols`（短非空字符串数组，从金额首尾循环去除，如 `["¥","￥"]`）与 `strip_thousands`（布尔，去除半角逗号），均为显式用户确认的清洗规则，不自动猜符号/千分位 |
| `date_strategy` | 对象 | `{"mode":"standard"}` 原样交标准校验（`YYYY-MM-DD HH:MM[:SS]`）；或 `{"mode":"strptime","format":"..."}` 按 Python `strptime` 解析后输出 `YYYY-MM-DD HH:MM:SS`。任何缺时间补 `00:00:00` 等隐含默认必须作为歧义项经用户确认 |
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

**合成正例/向量**：[examples/third-party-synthetic/qianji.mapping.draft.json](../examples/third-party-synthetic/qianji.mapping.draft.json) 对应钱迹合成夹具 `qianji.csv` 与 `examples/sample-ledger-context.json`（`source_header_row: 2`、5 个歧义项、逐项确认后才 run/verify）；完整正负样本清单见 [test-vectors/mapping-cases.json](../test-vectors/mapping-cases.json)。

> 9 类来源文档（`references/third-party-headers/*.md`）中的“mapping 草案示例”表格与 `test-vectors/third-party-header-cases.json` 的 `bindings`/`ignored_columns`/`must_confirm` 是可读草案说明；真正交给脚本的每个 mapping 必须符合上述 `rstar-mapping.v1` 字段，且每个实际源表头列恰好绑定一次或列入 `ignored_columns` 并写理由。银行对账单向量的 `币种` 只作绑定候选，不再同时列入 `ignored_columns`。

---

## 2. Rstar 旧 CSV（v4 / v1 / v2 / v3）

以下历史列名与映射规则依据仓库历史实现 `crates/rstar-storage/src/csvio.rs`、ADR-0081 §12/§13 与 `crates/rstar-storage/tests/s59_v12.rs`/验证向量；当前基线 `csvio.rs` 已改为标准 18 列统一导入导出，旧 CSV 不再由 App 直导，固定适配器以有版本与合成夹具的卡为准：

- **v4（14 列）**：`类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,币种,基准金额,原币金额,汇率x1000`
- **v1（14 列）**：`类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家`
- **v2（17 列）**：`类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家,基准金额,原币金额,汇率x1000`
- **v3（19 列）**：`类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种代码,商家,基准金额,原币金额,汇率e8,汇率日期,汇率来源`

映射到 18 列标准表：

| 旧列 | 目标列 | 转换规则 |
|---|---|---|
| `类型` | 1 `类型` | 保留 `支出`/`收入`/`转账`/`借贷`/`应付款`/`应收款`；若遇 `系统` 行则提示用户跳过（系统对账行不导入）。**退款子单/差额行提醒**：基线旧 v4 导出仅按 `book_id` 与 `deleted=0` 过滤，同样会把退款子单与差额行（`from_src=5`）作为普通收支文本导出；转换时如识别到备注/上下文表明为退款子单或差额行，不得静默当普通收支导入，须标为待用户确认，由用户决定跳过或明确保留。 |
| `日期` | 2 `日期` | 保留 `YYYY-MM-DD HH:MM:SS`（`HH:MM` 可保留或补 `:00`；缺失/异常日期标待确认，不猜）。 |
| `大类` / `小类` | 3 `大类` / 4 `小类` | 原样保留；转账置空。 |
| `金额` / `基准金额` | 5 `金额` | **关键防错**：普通行取 `金额`（或相等的 `基准金额`）；**历史外币快照行必须取 `基准金额` 放入第 5 列**（旧 v4/v2 第 5 列是原币金额，绝不能直接照搬到标准第 5 列！）。若旧 v1 含外币但无基准金额，标为**待用户确认**。 |
| `账户` | 6 `账户` | 原样保留（核对目标账本存活账户名）。 |
| `账户2` | 7 `对方账户` | 原样保留（转账必填且 `!= 账户`；收支留空）。 |
| `报销` | 8 `报销` | 原样保留 `""`/`待报销`/`已报销`（兼容历史「收入+报销」行）。 |
| — | 9 `不计收支` / 10 `不计预算` / 11 `收付状态` / 12 `借贷对方` / 15 `优惠` / 16 `手续费` | 旧 CSV 不含这些列，留空（或由用户补充）。 |
| `备注` | 13 `备注` | 原样保留；若旧文件 `图片`、`角色`、`标签`、`商家` 列含非空数据，告知用户这些字段不再随标准表格往返（是否忽略或摘要并入备注须经用户确认，不静默丢弃）。 |
| `币种` / `币种代码` | 14 `币种` | 转为大写 ISO 代码（如 `人民币`→`CNY`、`美元`→`USD`）；普通行留空或写主币 ISO。 |
| `原币金额` | 17 `原币金额` | 普通行留空；历史外币快照行保留（按该币种小数位校验）。 |
| `汇率x1000` | 18 `汇率x1000` | 普通行留空；历史外币快照行保留非负整数。旧 v3 仅有 `汇率e8` 时，**标为待用户确认**（用户确认换算规则后才可按 half-up 转为 `round_half_up(rate_e8 / 100_000)` 并校验符合容差公式，不私下按浮点换算）。 |

---

## 3. Rstar 旧 6 表 XLSX（10 列）

历史格式依据 ADR-0081 §12 与历史实现记录；当前基线 `crates/rstar-storage/src/xlsx_export.rs` 已改为标准 18 列导出，不能再当旧 6 表实现依据。旧 6 表固定适配器须在有版本记录与合成源/期望向量夹具后另卡立项。历史格式为含 6 张工作表：`支出`、`收入`、`转账`、`借贷`、`应付`、`应收`；每表表头固定 10 列：

`日期,金额,一级分类,二级分类,账户,对方账户,备注,报销,不计收支,收付`

合并映射至单表 `账单`（18 列）：

| 工作表名 | 第 1 列 `类型` | 第 11 列 `收付状态` |
|---|---|---|
| `支出` | `支出` | 留空 |
| `收入` | `收入` | 留空 |
| `转账` | `转账` | 留空 |
| `借贷` | `借贷` | 留空 |
| `应付` | `应付款` | 保留 `未付`/`已付` |
| `应收` | `应收款` | 保留 `未付`/`已付` |

其余列映射：`日期`→2（补 `:00` 若为 `YYYY-MM-DD HH:MM`）、`一级分类`→3、`二级分类`→4、`金额`→5、`账户`→6、`对方账户`→7、`报销`→8、`不计收支`→9、`备注`→13；旧 6 表不含 `不计预算`/`借贷对方`/`币种`/`优惠`/`手续费`/`原币金额`/`汇率x1000`，默认留空（若目标账本为主币则第 14 列可留空或填主币 ISO，不能凭空白猜外币）。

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
