# 导入边界、Phase 1 规范化与隐私口径（Skill 侧）

本页说明账单转换 Skill（`rstar-ledger-converter`）在 Phase 1 的导入边界与规范化口径：App 接收什么、哪些来源只能在 Skill 离线转换、编码/金额/日期/限额/恶意表格如何处理、缺失项清单承诺到哪里，以及错误、收据、报告与模型的隐私规则。规范语义以 [standard-ledger-v1.md](standard-ledger-v1.md)、[standard-ledger-v2.md](standard-ledger-v2.md)、[photo-package-v1.md](photo-package-v1.md) 为准；严格上下文见 [book-context-v1.md](book-context-v1.md)，表头与 mapping 字段见 [source-mappings.md](source-mappings.md)，首次使用见 [onboarding.md](onboarding.md)，错误恢复见 [troubleshooting.md](troubleshooting.md)。本页描述 `standard-ledger-v1` 与 Phase 1 转换口径；v2 校验与 `h1:` 导入键是 Skill 侧文件级能力（见 v2 规范），不表示 App 已支持 v2 导入导出，App 侧 v2 与导出前预检由后续卡实现。

## Q1 边界：App 只收标准数据，第三方与旧账单只在 Skill 离线转换

- **App 只接收**：当前 App 接收标准 18 列 `standard-ledger-v1` CSV/XLSX，以及 `photo-package-v1` 带图片账单包（ZIP，仅接受 v1 账单）。App 内不做任何第三方/旧账单直导，不解析微信、支付宝、银行、旧 Rstar 等源格式，也不自动创建账户、分类或成员；导入前必须由用户在本地把来源整理为上述标准格式。新版 App 的 v2 读取与导出前预检由后续卡实现，本 Skill 不虚称当前 App 已支持 v2。
- **固定适配器（有版本与合成夹具）**：只覆盖旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX，脚本为 `convert_rstar_legacy_csv.py` / `convert_rstar_legacy_xlsx.py`；同样走 `preview` → 用户本地 `confirm` 输入 `CONFIRM` → `run` → `verify`，不接受 `--yes` 或自动确认。
- **9 类第三方来源**：微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记。全部只在转换 Skill 离线处理：先读 [third-party-headers/README.md](third-party-headers/README.md) 与 [source-mappings.md](source-mappings.md) 的逐表头说明，模型只提 `mapping.draft.json` 草案与待确认项，用户本地 `preview` 逐项 `confirm` 生成 `mapping.confirmed.json`，再由 `safe_convert.py run/verify` 确定性重放；App 不做第三方直导。
- **不虚称支持**：小星记账当前未纳入固定适配器（缺当前基线依据与合成 xlsx 夹具），不得编造其 adapter 命令/参数；二进制 `.xls` 不支持（报 `adapter_unsupported_xls` / `unsupported_extension`，请先另存为 `.xlsx`）。不要在文档、提示或对话中声称已支持未内置来源；9 类第三方并不等于自动解析所有导出变体。

## 编码与字节

- **CSV 白名单**：只接受 UTF-8（可带 BOM）或 GB18030/GBK（GB18030 严格解码覆盖 GBK）；输出为标准 UTF-8（CSV 带 BOM + LF，XLSX 为最小 OOXML）。
- **非法字节稳定拒绝**：违反 UTF-8/GB18030/GBK 的非法或截断字节报 `invalid_utf8`，不静默替换为替代字符、不忽略坏字节、不把原文/路径/订单号带进退化信息；UTF-16/UTF-32 BOM 报 `unsupported_encoding` 并提示本地另存为 UTF-8；含 NUL 报 `invalid_char`。源文件编码修复/解密不在脚本内执行，请在本地转换后重跑。
- **无泄漏**：编码/解析错误只输出稳定码、行号/列名与脱敏说明；CLI 失败不回显源原文、订单号标记或临时绝对路径。

## 金额清洗与歧义

- **只按用户确认的规则清洗**：`amount_strategy.mode=direct` 直接要求非负定点金额；`mode=signed` 根据清洗后的前导 `-`/`+` 决定 `negative_type`/`positive_type`（默认 `支出`/`收入`）并移除符号，非负值才进入 v1。可选的 `strip_symbols` 只去除用户显式确认的首尾币种符号（如 `￥`、`$`），`strip_thousands` 只去除合法千分位分组；不自动猜符号/千分位/正负方向。
- **全角与符号**：全角 ASCII 数字/标点与表意空格先规范化为半角，再按已确认规则清洗；例如 `￥－１，２３４．５０`（确认 `￥` 与千分位、signed）清洗得到带符号文本 `-1234.50`，`signed` 移除前导 `-` 并把类型定为 `支出`，最终输出非负 `1234.50`。未被确认的币种符号或符号位置不合法（如 `-￥1,234.50`）保留原样交严格校验拒绝；正负号只识别首字符 `-`/`+`，尾随正负号（如 `12.34-`）不自动改写，保留交严格校验报 `amount_invalid`。
- **千分位合法 vs 非法**：合法分组只匹配整数段 `1,234,567` 或 `\d{1,3}(,\d{3})+`（可带正负号与小数），例如 `1,234.50` 可去除逗号；`1,23`、`12,34.56`、`1,2,3`、`1,234,56`、`,123`、`1,234,`、`12.34,56`、`1e3`、全角多点 `１２．３４．５６` 等非法或歧义金额保留原样，由严格校验稳定报 `amount_invalid`，不静默改成另一个数。
- **歧义不静默**：金额方向/符号/多币种/原币金额/汇率等不确定项必须在 mapping 的 `ambiguities` 中列明并由用户逐项确认，未确认草案不能 `run`/`verify`（`mapping_ambiguity_unconfirmed`）；旧格式适配器遇到负金额符号、缺时间等歧义直接报 `needs_user_confirmation` 并停下等用户确认。最终 v1 只写 ASCII 非负定点金额（按账本主币小数位，禁浮点、科学计数、符号残留）。金额清洗与歧义回归向量见 [import-normalization-cases.json](../test-vectors/import-normalization-cases.json) 与 [import-vectors-cases.json](../test-vectors/import-vectors-cases.json)。

## 日期文本与 XLSX 数值日期（仅 Skill 侧）

- **文本日期规范化**：常见无歧义格式规范化为 `YYYY-MM-DD HH:MM:SS`，包括 `YYYY-MM-DD HH:MM[:SS]`、`YYYY/M/D H:MM[:SS]`、点分日期时间、中文 `YYYY年M月D日 H时MM分[SS秒]` 与紧凑 `YYYYMMDDHHMMSS` 等；支持全角数字/标点与表意空格。缺时间或日序/年序歧义（如仅日期 `2026-08-15`、`2026/8/15`、`2026-02-30`、`2024-02-29`，或 `05/08/2026 10:30`、`15/08/2026 10:30`）报 `needs_user_confirmation`，不猜默认 `00:00:00`；`auto` 策略先按日期形态判定，仅日期即使日历非法或是闰日也先按缺少时间报歧义，不会给出 `invalid_date` 或通过；带时间或非歧义格式再校验日历/时间，如 `2026-02-30 10:00`、`2026-08-15 24:00`、`2026-08-15 10:60` 报 `invalid_date`，带时间的合法闰日 `2024-02-29 10:00`（或 `2024-02-29 23:59:59`）可用。
- **XLSX 数值日期**：只有带日期样式的数值单元格（内置日期/时间格式 ID 或自定义日期格式码）由 Skill 读取层转换为 `YYYY-MM-DD HH:MM:SS`；非日期样式的数字保持原十进制文本，不猜成日期。
  - **1900 规则**：序列 `0` → `1899-12-31 00:00:00`，`1` → `1900-01-01 00:00:00`，`59` → `1900-02-28 00:00:00`；假闰日序列 `60` 拒绝并报 `invalid_date`（不伪造 `1900-02-29`）；负数、越界、非数字日期样式单元格同样报 `invalid_date`。
  - **1904 规则**：按工作簿 `date1904` 标记，序列 `0` → `1904-01-01 00:00:00`，`1` → `1904-01-02 00:00:00`。
  - **小数秒与本地墙上时间**：用精确十进制定点/整数运算把小数部分 half-up 舍入到最接近的秒，不经过二进制浮点；跨秒可进位到下一天（如 `46249.999995` → `2026-08-16 00:00:00`）。数值/文本日期均按本地墙上时间原样输出，不做时区换算、不加减 UTC 偏移。
- **Skill 侧不等于 App 支持**：以上日期文本规范化与 XLSX 数值日期转换都是转换 Skill 的离线规范化行为，**不表示 App 支持数值日期或日期样式解析**。App 只按文本日期读取；遇到 XLSX 数值日期时提示「日期列需为文本」，请先在本地转换为文本（或由 Skill 离线规范化为标准文本表）后再导入。旧格式适配器遇到日期歧义同样报 `needs_user_confirmation`，不猜默认时间。

## 源解析限额、恶意表格与公式文本

- **硬限额**（CSV/XLSX 共用解析边界）：文件 ≤64 MiB（`file_too_large`）；数据行 ≤50,000（`too_many_rows`）；单字段/单元格文本 ≤1 MiB UTF-8 字节（`field_too_large`）；单行记录 ≤4 MiB（`row_too_large`；CSV 按含逗号、引号、字段和行结束符的原始 UTF-8 记录字节计长，XLSX 按单元格文本合计）；CSV 单条记录 >256 列报 `too_many_columns`（在展开巨型字段列表前拒绝），XLSX 单元格列索引达到扫描上限报 `invalid_xlsx`；XLSX ZIP 条目 ≤256（`xlsx_too_many_entries`）；单 XML 条目 ≤16 MiB（`xml_entry_too_large`）；累计解压 XML ≤48 MiB（`xlsx_too_large`）。超限稳定报错、非 0 退出、不产生半成品、不耗尽内存；测试可用小阈值/内存合成载荷覆盖，不把超大文件写入仓库。
- **加密与恶意容器**：OLE/加密二进制工作簿报 `encrypted_file`，加密 ZIP 条目报 `encrypted_zip`；脚本不尝试解密或破解口令，提示用户在本地导出明文 CSV/XLSX 后重试。拒绝 DTD/ENTITY（`xml_dtd_forbidden`，含 UTF-16 编码形式）、路径穿越/反斜杠（`unsafe_zip_path`）、符号链接/异常条目（`unsafe_zip_entry`）、重复 ZIP 条目（`duplicate_zip_entry`）、非存储/Deflate 压缩（`unsupported_compression`）、公式单元格 `<f>`（含 shared 公式，`formula_not_allowed`）、外部关系/外链部件（`external_link_forbidden`）与超宽列（`invalid_xlsx`）。失败均为稳定码/非 0 退出，不写半成品、不执行公式或外链。
- **公式样文本 `= + - @` 安全往返**：v1 值域内的账户、分类、成员与备注等字段若以 `= + - @` 开头，一律按普通文本保存与校验，不执行公式；写出的 XLSX 使用文本单元格（`inlineStr`）而非 `<f>` 公式标签，CSV/XLSX 往返保持原值并通过严格校验与 `safe_convert.py verify`；v1 输出 18 列不含 `h1:`。用第三方电子表格打开外部 CSV 时仍请留意该软件自身的公式解释行为。

## 缺失项/建项清单（Phase 1 只出清单）

- **命令与输出**：`safe_convert.py missing-items --source <源> --mapping <draft-or-confirmed.json> --context <严格 ctx> [--out <本地 json>]` 只读输出确定性 `rstar-missing-items.v1` 本地 JSON（最多 200 项，超出 `missing_items_truncated` 标记）；字段含 `kind`（`account`/`group`/`category`/`member`/`currency`）、`name`、`detail_type`、`parent_group_name`、`ambiguous`、`candidates`、`name_conflict`、`conflicting_parent_groups`、`suggested_actions`、`create_defaults`、`reference_count`、`referenced_rows`。
- **行级过滤**：与 `validate_table` 一致，只对没有其他行级错误的有效行计算缺项；缺账户/大类/小类/成员与受支持但未在 context 配置（或已删）的币种列入清单。坏日期/坏金额/未知枚举、外币快照缺原币金额或汇率、汇率不合法或不匹配、停用/小数位不支持币种、未知非 ISO 币种（如 `ZZZ`）整行跳过，不列其缺项。
- **歧义与上下文**：context 中重名引用标 `ambiguous:true`，并按 context 出现次数列出 `candidates`（context 仅携带名称，无实体 id）；跨父组同名小类标 `name_conflict` 与 `conflicting_parent_groups`；借贷行带 `借贷对方` 而 strict context 缺 `members` 键时报 `context_incomplete`；币种只建议 `map_existing`。
- **清单与自动建项边界**：Phase 1 只输出清单/请求用户确认，不自动建项、不写 App 数据库/实体、不改 App 账本；固定适配器、`safe_convert.py`（含 `missing-items`）与所有 v1 输出固定 18 列，不承载 `h1:` 导入键或重复/冲突报告；也不把缺失项名称写进错误 JSON、receipt 或日志。`--out` 时 stdout 只输出 `ok`/`mode`/`deliverable`/`command`/`total_errors`/`missing_item_count`/`missing_items_truncated`/`output_sha256` 等状态与计数摘要（不含缺项名称/路径），缺项名称只存在显式本地 JSON 中。
- **v2 与 `h1:`（Skill 侧文件级）**：`validate_ledger_table.py` 按版本识别 v1（18 列）/v2（`#rstar-standard-ledger-v2` + 29 列），未知 `#rstar-standard-ledger-` 版本报 `standard_ledger_version_unsupported`；v2 校验要求完整严格 `--ledger-context`，失败按稳定码、行号、列名脱敏返回；`scripts/import_key.py make/validate/report` 提供 `h1:` 生成、校验与文件内重复报告，重复/冲突默认整单拒绝且无跳过/独立行/覆盖，不回显订单号或键值；`csv_xlsx_convert.py` 对 v2 无损互转保留标记、29 列与 `h1:`，v1 输出绝不含 `h1:` 或新列；`photo-package-v1` 遇到 v2 明确拒绝。Skill 不导出 App 账本、不写 App DB、不做 App 导出前预检或 `photo-package-v2`。

## 隐私规则

- **不回显敏感内容**：校验错误、报告与缺失项摘要不回显源原文、备注、逐行金额、姓名/卡号、订单号、账户/分类/成员名、绝对路径或损坏的 `img_json` 原文；错误只给稳定码、行列定位与脱敏说明，缺失项名称只写显式本地 `missing-items` JSON。**receipt 口径**：receipt 不回显源原文、备注、逐行金额、姓名/卡号、订单号、名称、绝对路径或损坏 `img_json`，但按设计含行数、排除计数与 `total_amount_cents` 总金额等聚合摘要供本地核对，分享前仍请脱敏。
- **本地离线**：Skill 脚本仅在本机运行（Python 3.8+ 标准库、零第三方依赖、零联网、零子进程、只读源文件、不回写源文件）；默认不联网、不上传用户账单或截图，不自动调用云端服务。receipt 只用于本地核对，不放进 App 导入物，分享前请自行脱敏。
- **模型分工**：模型只负责提议 mapping 草案、表头含义与待确认问题；不能代替用户确认、不能手写 `confirmations` 或声称已经运行本地校验/转换；用户在本机逐项 `confirm` 后，由确定性脚本 `run`/`verify` 重放与验收。云端模型 harness 的对话/附件可能按服务商条款上传，接触真实数据前须取得数据主人明确同意并先脱敏；优先本地离线模型与本地脚本，禁止默认上传真实账单/截图/账户/订单/令牌。
- **测试合成与脱敏**：示例、夹具、测试向量与本文档只使用合成数据（合成账户/分类/成员名、`http://example.invalid` 等）；真实账单、真实截图、商户/订单号、账户卡号、个人路径或令牌不得进入仓库、示例、草稿、对话或提交。合成订单号格式仅用于注入/泄漏负例测试，不代表真实单据。
