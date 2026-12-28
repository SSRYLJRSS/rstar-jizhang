# 排障：rstar-ledger-converter 常见错误与恢复

本页按「症状/错误码 → 原因 → 修复 → 重跑」组织，配合 [beginner-guide.md](beginner-guide.md) 与 [onboarding.md](onboarding.md) 的首次使用步骤阅读；统一包规则见 [ledger-package-v1.md](ledger-package-v1.md)，严格上下文规则见 [book-context-v1.md](book-context-v1.md)，v2 版本识别、29 列与 `h1:` 规则见 [standard-ledger-v2.md](standard-ledger-v2.md)，第三方 8 类表头与问用户话术见 [third-party-headers/README.md](third-party-headers/README.md)，图文包流程见 [photo-workflow.md](photo-workflow.md)，图文包 v2 规则见 [photo-package-v2.md](photo-package-v2.md)，账户初始化包规则见 [rstar-account-init-v1.md](rstar-account-init-v1.md)，导入边界、Phase 1 规范化与隐私口径见 [import-phase1-semantics.md](import-phase1-semantics.md)。

## 先确认终端与 Python

| 症状 | 原因 | 修复与重跑 |
|---|---|---|
| PowerShell / CMD 报 `py` 不是命令 | 未安装 Python Launcher 或未加入 PATH | 先试 `python --version`；仍没有时向用户说明并取得明确请求后再安装 Python 3.8+，新开终端重跑 |
| macOS / Linux 报 `python3: command not found` | 未安装 Python 或 PATH 未包含 | 按系统说明安装 Python 3.8+（先取得用户明确请求）；Skill 不自动安装、不联网、不 pip |
| 粘贴 `bash ...` 到 PowerShell / CMD 报错 | 首启教程不依赖 Bash；门禁脚本只给维护者在 Git Bash / macOS / Linux 运行 | 首次使用改用本页与 [onboarding.md](onboarding.md) 的 PowerShell / CMD 单行命令；维护者门禁需在 Git Bash 执行 |
| 纯聊天 Agent 声称已校验或已确认 | 纯聊天环境不能运行本地脚本 | 它只能产出 `draft` 草案与待确认项；最终文件必须在本机终端运行脚本生成并复核 |

## 退出码与统一 JSON 形状

- `0`：通过；`1`：内容校验失败或 mapping/receipt 校验失败；`2`：参数、严格 context 或 IO 错误。
- 表格/图文命令（`validate_ledger_table.py`、`build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py`）的 JSON 都是单行紧凑 JSON，顶层键序固定 `ok,mode,deliverable,...`（`validate_account_init.py` 使用下面的独立形状）：
  - 成功（退出码 `0`）：必含 `"mode":"strict_context","deliverable":true`；精确形状见下表。
  - 失败（退出码 `1` 或 `2`）：`{"ok":false,"mode":"strict_context","deliverable":false,"errors":[...]}`，`errors` 非空，不输出半成功结果。
  - 缺 `--ledger-context`（退出码 `2`，不生成任何交付物、不输出 `ok:true`）：

    ```json
    {"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}
    ```

    `validate_ledger_table.py` 不带 `--json` 时在 stderr 输出 `error: context_required: missing required --ledger-context` 与 usage，退出码 `2`。
- `safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 使用 `--context`（不是 `--ledger-context`）；缺 `--context` 时 stdout 输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --context"}]}` 并退出 `2`。
- `validate_account_init.py <csv> --ledger-context <ctx> [--json]` 使用独立 JSON 形状：顶层固定 `ok`/`format_version`/`total`/`valid_rows`/`invalid_rows`/`issues`（`format_version` 恒 `"rstar-account-init-v1"`）；成功退出 `0`，格式/坏行拒绝退出 `1`（`ok:false` 仍含计数与最多 200 条 `issues`，每条 `line`/`code`/`reason`），严格 context 错误（如 `context_required`、`context_option_conflict`、`context_*`、`currency_*`）或输入文件读取失败（`CSV_ERR:io`，缺文件/目录/不可读等）退出 `2`；这些 context/IO 错误带 `--json` 时仍输出同形状 6 键 JSON（`issues[0].code` 为对应稳定码），不带 `--json` 时写 stderr。纯参数/用法错误（未知选项、选项缺值、重复选项、多余位置参数、非法 `--book-decimals`，以及在已给严格 context 时缺输入位置参数）即使带 `--json` 也只写 stderr `error: ...` 与 usage、不输出 JSON，退出 `2`。缺 `--ledger-context` 且带 `--json` 时精确输出 `{"ok":false,"format_version":"rstar-account-init-v1","total":0,"valid_rows":0,"invalid_rows":0,"issues":[{"line":0,"code":"context_required","reason":"missing required --ledger-context"}]}`。文件级错误 `line=0`（`invalid_csv` 带出错行号）。
- 以下表格/photo 命令的成功精确输出（合成示例数据）：

| 命令 | 成功精确输出（退出码 `0`） |
|---|---|
| `validate_ledger_table.py <csv> --ledger-context <ctx> --json` | `{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}`（XLSX 输入时 `"format":"xlsx"`；`rows` 随数据变化） |
| `validate_photo_package.py <zip> --ledger-context <ctx>` | `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}` |
| `build_photo_package.py ... --ledger-context <ctx>` | `{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}` |
| `export_photo_package.py ... --ledger-context <ctx>` | `{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}` |
| `validate_account_init.py <csv> --ledger-context <ctx> --json` | `{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}`（模板 8 行；计数随数据变化） |

## 固定适配器错误码（旧 Rstar CSV / 旧 6 表 XLSX）

`convert_rstar_legacy_csv.py` / `convert_rstar_legacy_xlsx.py` 的 `preview`/`confirm`/`run`/`verify` 使用 `--context`，失败同样输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"...","detail":"..."}]}`；退出码 `1` 为内容/确认/校验失败，`2` 为参数、context、IO 或扩展名错误。两段交互确认与完整命令见 [onboarding.md](onboarding.md) 第 3 步。

| 错误码 | 原因 | 修复与重跑 |
|---|---|---|
| `adapter_header_mismatch` / `adapter_missing_header` / `adapter_unexpected_header` / `adapter_unknown_version` | 源表头与对应旧 Rstar CSV 版本的精确表头/指纹不符，或 `--version` 与源表头不一致/未知 | 不改 adapter、不退到 generic mapping；重新导出源或核对版本后重跑 `preview`，多列/少列/改名/重排都必须拒绝 |
| `adapter_unsupported_xls` / `unsupported_extension` | 旧 6 表适配器收到二进制 `.xls` 或非 `.xlsx`，或 CSV 适配器收到非 `.csv` | `.xls` 先另存为 `.xlsx`；旧 CSV 用 `.csv`，旧 6 表用 `.xlsx` 后重跑 |
| `needs_user_confirmation` / `confirmation_aborted` / `confirmation_value_invalid` | 确认时选了「取消并停在待确认」、最终未输入 `CONFIRM`、输入结束或确认值为空；旧格式源日期缺时间/日序歧义或金额带负号也会报 `needs_user_confirmation`（不猜默认）；传 `--yes` 则报 `error: unknown option --yes` 退出 `2` | 本地交互重跑 `confirm`，逐项输入候选编号或原文并在最后输入字面量 `CONFIRM`；源日期/金额歧义先让用户确认真实日期时间与正负方向/类型，再修源或改标准表；不接受 `--yes` 或自动确认 |
| `adapter_confirmation_unreadable` / `adapter_confirmation_invalid` / `adapter_confirmation_mismatch` / `adapter_not_confirmed` / `adapter_version_mismatch` | 确认文件缺失、被手改/篡改、不是 `confirmed`，或源/context/表头/草案哈希已变 | 不要手改确认文件；从当前源与 context 重新 `confirm` 生成确认文件，再 `run`/`verify` |
| `adapter_missing_sheet` / `adapter_unexpected_sheet` / `adapter_duplicate_sheet` / `adapter_formula_not_allowed` / `invalid_xlsx` / `column_count_mismatch` / `xml_dtd_forbidden` / `unsafe_zip_path` / `unsafe_zip_entry` / `external_link_forbidden` / `adapter_xlsx_too_many_entries` / `adapter_xlsx_duplicate_entry` / `adapter_xlsx_encrypted` / `adapter_xlsx_unsupported_compression` / `encrypted_file` / `field_too_large` / `row_too_large` | 旧 6 表不是且仅是 `支出/收入/转账/借贷/应付/应收` 6 张表、每表 10 列表头不符、数据行超 10 列、含公式、外链、DTD/ENTITY、路径穿越、符号链接、加密/重复/超限条目或超限单元格/行；OLE/加密二进制工作簿报 `encrypted_file` | 从源重新导出标准旧 6 表明文 XLSX（无公式、无外部链接、无多余表、≤256 条目），不要手改 XLSX 内部 XML；加密/口令文件先本地导出明文再试 |
| `adapter_row_invalid` / `rate_invalid` | 旧行金额字段矛盾、基准行汇率非 identity，或 v3 `汇率e8` 非整数/越界 | 核对源数据与用户确认的数值；v3 需确认 half-up 整数换算，不按浮点改汇率 |
| `artifact_mismatch` / `receipt_mismatch` / `receipt_missing` / `receipt_snapshot_mismatch` | 输出、确认快照、context 快照或 receipt 缺失/被改，或事后改了源/确认/context | 重新 `run` 生成输出与 `work/receipts/<run-id>/`，再 `verify`；不要手写 receipt 或拿旧产物冒充最终交付 |

## 账户初始化包错误码（rstar-account-init-v1）

`validate_account_init.py` 只读校验账户初始化 CSV，必须带严格 `--ledger-context`；输出与 [rstar-account-init-v1.md](rstar-account-init-v1.md) 和 Storage `account_init.rs` 的稳定码一致。错误与 `issues[].reason` 只给源行号、稳定码、脱敏短句，不回显账户名、金额、图标原文、路径或卡号；`issues` 最多 200 条，空行不计入 `total`，文件级错误 `line=0`（`CSV_ERR:invalid_csv` 带出错行号）。

| 错误码（`code`） | 原因 | 修复与重跑 |
|---|---|---|
| `CSV_ERR:invalid_utf8` | 源文件不是合法 UTF-8 | 在本地另存为 UTF-8（可带 BOM）后重跑；不静默替换或忽略非法字节 |
| `CSV_ERR:invalid_header` | 空文件/缺标记/缺表头/表头不匹配/首行不是 `#rstar-account-init-v1` | 从 `templates/rstar-account-init-v1.csv` 复制，保留第一行精确 `#rstar-account-init-v1` 与第二行精确 9 列表头，不增删/改名/重排 |
| `CSV_ERR:account_init_version_unsupported` | 首条非空记录以 `#rstar-account-init-` 开头但版本未知（含标记尾随空格的 Storage 既有行为） | 此文件需新版 Rstar；用当前模板/支持的 v1 标记，去掉标记尾随空格后重跑 |
| `CSV_ERR:invalid_csv` | RFC 4180 解析失败：未转义引号、引号闭合后多余字符、未闭合引号 | 含逗号/双引号/换行的字段按 RFC 4180 用双引号包裹并把内部 `"` 写成 `""`；检查引号闭合后重跑 |
| `CSV_ERR:invalid_utf8`（UTF-16/32 等非 UTF-8） | 本校验器只按 UTF-8 严格解码；带 BOM 的 UTF-16/32 等非 UTF-8 字节同样报 `CSV_ERR:invalid_utf8`（不转码、不解密；字节若恰好是合法 UTF-8 则继续按表头/内容报稳定码） | 在本地另存为严格 UTF-8（可带 BOM）后重跑 |
| `CSV_ERR:too_many_rows` | 文件 >64 MiB 或非空数据行 >2,000 | 拆分账户清单或精简空行；单文件 ≤64 MiB、数据行 ≤2,000，空行跳过但文件字节上限仍生效 |
| `CSV_ERR:io` | 文件不存在、路径是目录、不可读或无权限等读取失败 | 确认路径是本地可读普通 CSV 文件后重跑；退出码 `2`（带 `--json` 输出上述 6 键错误 JSON，`line=0`），错误不回显路径 |
| `FX_ERR:currency_invalid` | `币种` 非空且既不是主币 ISO（ASCII 大小写不敏感）也不是主币名称（含已有非主币账户场景） | 改为留空、目标账本主币 ISO（如 `CNY`/`JPY`）或主币名称；v1 不支持多币种/自动建币种 |
| `column_count` | 某数据行列数不等于 9 | 修正该行到精确 9 列（含空列），不要省略尾随逗号 |
| `account_name_invalid` | `名称` trim 后为空或含 NUL | 填非空账户名并去掉非法 NUL 字符 |
| `account_dup_in_file` | 同文件内 `trim(名称)` 重复（后者报错） | 合并或改名重复账户后重跑；文件内重名整包拒绝 |
| `account_type_invalid` | `类型` 不是精确 8 种中文 token（`现金`/`储蓄卡`/`信用卡`/`净资产`/`投资`/`储值卡`/`虚拟`/`借款负债`） | 改为精确 token；不支持英文、旧别名或自定义类型 |
| `account_icon_too_long` | `图标` trim 后 Unicode 字符数 >64 | 缩短到 ≤64 字符（中文按字符数计），空表示无图标 |
| `account_opening_invalid` | `期初余额` 非空但不符合主币小数位严格定点、含符号/千分位/科学计数/多余小数位或超出 ±1e13 分 | 空=0、允许前导 `-`、按主币 0/2 位小数填纯 ASCII 定点数（如 `123.45`、`-50.00`、JPY `123`）；`|cents| <= 1e13` |
| `account_limit_invalid` | `信用卡额度` 非空但不是非负严格定点（含负号/正号/超界/小数位不符） | 空或 0=无；按主币小数位填非负定点且 ≤1e13 分；仅信用卡可使用 |
| `account_field_not_allowed` | 非 `信用卡` 填了非零额度/账单日/还款日 | 非信用卡把额度/日期留空或填 0（`0`/`0.00`/空允许）；只有信用卡可填非零额度与日期 |
| `account_billing_date_invalid` | `账单日` 非空/非 0 但不是 1..31 整数（含负数、字母、越界；先于非信用卡字段顺序报错） | 空或 0=无，否则填 1..31 的 ASCII 整数 |
| `account_repay_date_invalid` | `还款日` 非空/非 0 但不是 1..31 整数 | 空或 0=无，否则填 1..31 的 ASCII 整数 |
| `include_in_net_invalid` | `计入净资产` 不是留空、`是` 或 `否` | 填空（默认计入）、`是` 或 `否`；不要填 `true`/`1` 等 |
| `account_ambiguous` | 目标账本存在多个同名存活账户（Storage 预检口径） | 先在 App 账户管理改名/合并同名账户；本离线校验器只做文件级/主币规则，不读取账本 DB，此码说明 App 预检边界 |
| `context_required` / `context_unreadable` / `context_invalid_json` / `context_incomplete` / `context_unknown_field` / `context_schema_unsupported` / `context_option_conflict` | 漏带 `--ledger-context`、context 不可读/非严格 JSON/缺字段/未知字段/schema 不符，或同时传旧 `--book-base`/`--book-decimals` | 用 `make_book_context.py` 或 `templates/book-context.v1.json` 准备严格 `rstar-book-context.v1`，只保留 `--ledger-context <ctx.json>` 后重跑（退出 `2`） |
| `currency_decimals_unsupported` / `currency_disabled` / `currency_unknown` | context 主币小数位未知/不为 0 或 2、停用或不存在（主币加载阶段即拒绝） | 在严格 context 中修正 `base_currency` 对应币种为启用、未删除、小数位 0 或 2；v1 仅支持主币 |
| `account_export_duplicate_name`（仅 App 导出侧） | App 导出账户初始化包时同账本存活账户 `trim(name)` 重名 ≥2 | 不是本离线校验器错误；在 App 账户管理改名或合并后重新导出，不猜选/不自动重命名 |
| `preflight_stale` / `update_selection_invalid`（仅 App 提交侧） | App 预检后源文件已变，或显式更新名单含未知/重复/新建账户名 | 重新在 App 预检确认；更新名单只允许不重复的有效已有账户名；本 Skill 不实现提交/导出 API |

> 账户初始化包仅顺序导入：先导本包再导流水，或先经 Q2 流水自动建账户（期初 0）后再导本包（同名已有账户默认保持不动、不叠加期初）；不与流水共用同一次确认/事务，不提供合并 API 或一键批次撤销。v1 不支持多币种。

## 症状 / 错误码 → 原因 → 修复 → 重跑

| 症状 / 错误码 | 原因 | 修复与重跑 |
|---|---|---|
| `invalid_header` | 输入不是标准 18 列 v1 表头，或 v2 标记后不是精确 29 列表头、无标记的 29 列表头；或试图用已删除的 `--allow-nonstandard-header` | 该参数已删除（传入报 `error: unknown option` 退出 `2`）；按 [source-mappings.md](source-mappings.md) 与 [third-party-headers/README.md](third-party-headers/README.md) 走确认 mapping 或固定适配器生成标准表，再用 `validate_ledger_table.py ... --ledger-context ... --json` 重跑；v2 文件按 [standard-ledger-v2.md](standard-ledger-v2.md) 写标记与 29 列表头 |
| `standard_ledger_version_unsupported` | 首条非空记录以 `#rstar-standard-ledger-` 开头但不是 v1 18 列表头或 v2 标记 `#rstar-standard-ledger-v2`（如 v3） | 此文件需新版 Rstar；不要按 v1/v2 猜测或部分读取，升级 App/Skill 或由导出方重新导出支持的版本 |
| `v2_row_role_invalid` / `v2_row_key_invalid` / `v2_row_key_duplicate` / `v2_parent_key_invalid` / `v2_refund_parent_mismatch` / `v2_combo_invalid` | v2 行角色非法、`h2:` 行键格式/唯一性/父行键错误、退款父子类型不符、组合组键/组名非法，或退款父单/退款行填写组合字段（文件结构错误） | 按 [standard-ledger-v2.md](standard-ledger-v2.md) 第 2–3 节修正行角色、行键与组合/退款结构后整文件重跑；`v2_combo_invalid` 管文件结构，DB 重叠由 App 导出预检 `export_refund_combo_overlap` 拦截（Skill 不实现导出） |
| `v2_refund_sign_invalid` / `v2_refund_duplicate_diff` / `v2_refund_over_amount` / `v2_refund_field_not_allowed` | 退款子单符号错误、同父单重复差额、退款累计超过父单金额，或退款行填写禁止字段 | 按 v2 规范修正退款行字段/金额/父子关系；整单稳定拒绝、零写入，不进入坏行跳过 |
| `v2_loan_role_invalid` / `v2_target_amount_not_allowed` / `v2_due_date_not_allowed` / `v2_fee_included_invalid` / `v2_is_reimburse_invalid` | 非借贷填写借贷方向、非转账/借贷填写对方金额、非借贷填写到期还款日、手续费含金额非法、非普通行填写是否报销或值非法 | 按列定义清空不允许的列或修正枚举/格式；余额与报销语义见 v2 规范第 2–3 节 |
| `v2_import_key_invalid` / `v2_import_key_duplicate` | v2 导入键不是空或 `h1:[0-9a-f]{64}`（不接受 `app_key:order_id` 明文），或同文件内重复非空导入键 | 用 `import_key.py make` 重新生成并只读运行 `import_key.py report --ledger <v2文件>` 定位重复行；默认整单拒绝、无跳过/独立行/覆盖，不回显键值或订单号 |
| `context_required` | 表格/图文/账户初始化命令漏带 `--ledger-context`，或 `safe_convert.py` 漏带 `--context` | 用 `make_book_context.py` 准备严格 context；五个校验命令加 `--ledger-context <ctx.json>`，`safe_convert.py` 加 `--context <ctx.json>` 后重跑；不存在无 context 通过路径 |
| `context_unreadable` | context 文件不存在或不可读 | 确认路径存在且为 UTF-8 文件；重新生成或修正路径后重跑 |
| `context_invalid_json` | context 不是严格 JSON（注释、尾逗号、重复键、`NaN` 等） | 用向导重写或改严格 JSON；不要往 JSON 里写注释 |
| `context_incomplete` | 缺必需键（`schema`/`base_currency`/`currencies`/`accounts`/`groups`）、空数组、重复/空白名称、类型错误，或有非空 `借贷对方` 时缺 `members` 键 | 按 [book-context-v1.md](book-context-v1.md) 补全；`members` 可为 `[]`，但不能缺键或伪造成员名 |
| `context_unknown_field` | 顶层或 `currencies` 项出现未知字段 | 删除未知字段；只保留 `schema`/`base_currency`/`currencies`/`accounts`/`members`/`groups` |
| `context_schema_unsupported` | `schema` 不是 `"rstar-book-context.v1"` | 改成 `"rstar-book-context.v1"` 后重跑 |
| `context_option_conflict` | 同时传了已弃用的 `--book-base`/`--book-decimals` 与 `--ledger-context` | 删除旧参数，只保留完整严格 `--ledger-context` |
| `account_missing` / `account_ambiguous` / `target_account_missing` / `target_account_ambiguous` / `target_account_same` | 目标账本无此存活账户、重名、转账对方账户等于自身或缺失 | 回 Rstar 确认存活账户名，更新 context 或 mapping 后重跑；不自动新建账户。只想知道缺哪些账户/分类/成员，可先只读运行 `safe_convert.py missing-items --source <源> --mapping <draft-or-confirmed.json> --context <ctx> [--out <本地 json>]`（缺项名称只写该显式本地 JSON，不出现在错误/receipt） |
| `unsupported_encoding` / `invalid_utf8` / `invalid_char` | CSV/源不是白名单编码：UTF-16/UTF-32 BOM 报 `unsupported_encoding`；不符合 UTF-8/GB18030/GBK 的非法字节报 `invalid_utf8`（不静默替换）；NUL 报 `invalid_char` | 在本地把源另存为 UTF-8（可选 BOM）或 GBK/GB18030 后重跑；源文件加解密/修复不在脚本内做 |
| `file_too_large` / `too_many_rows` / `too_many_columns` / `field_too_large` / `row_too_large` / `xlsx_too_many_entries` / `xml_entry_too_large` / `xlsx_too_large` / `duplicate_zip_entry` / `unsafe_zip_entry` / `unsupported_compression` / `encrypted_zip` / `encrypted_file` / `formula_not_allowed` / `external_link_forbidden` / `xml_dtd_forbidden` / `unsafe_zip_path` | 文件/单字段/单行（CSV 含逗号/引号/行结束符的原始记录）/数据行超限；CSV 记录列数超过 256；XLSX 条目或 XML 超限；ZIP 重复/符号链接/异常压缩/加密条目，OLE 加密工作簿，公式单元格 `<f>`，外部关系/外链，DTD/ENTITY 或路径穿越 | 拆分或精简源（CSV/XLSX ≤64 MiB、数据行 ≤50,000、单字段 ≤1 MiB、单行 ≤4 MiB、CSV 每行 ≤256 列、XLSX 条目 ≤256、累计 XML ≤48 MiB），在表格软件本地另存明文无公式、无外链的 `.xlsx`/`.csv` 后重跑；脚本不执行公式、不解密、不放宽解析 |
| `category_missing` / `category_ambiguous` / `category_not_allowed` / `group_missing` / `category_without_group` | 目标大类/小类不存在、重名或类型不允许（如转账填了大类） | 按目标账本已有分类修正 mapping/context；转账大类/小类留空；不猜分类 |
| `currency_disabled` / `currency_unknown` / `currency_decimals_unsupported` | 输出行实际引用了停用币种、已删/不存在币种、`decimals_unknown=true` 或小数位不是 0/2 的币种（如 `KWD`） | context 可以列出这些币种，但输出行不能引用；改用账本主币/受支持币种，或先在账本处理币种后再重跑 |
| `member_missing` / `member_ambiguous` / `loan_member_not_allowed` | 借贷行 `借贷对方` 非空但 `members` 缺失/为空/找不到或重名，或非借贷行填了借贷对方 | 在 Rstar 确认存活成员并写入 `members`（或让用户确认为 `[]` 并跳过/修正该行）；非借贷行清空第 12 列 |
| `amount_invalid` / `amount_invalid_decimals` / `amount_overflow` | 金额不是非负定点十进制、小数位/符号/科学计数/千分位非法；仅按用户确认的 `amount_strategy` 先清全角数字/标点、首尾币种符号与合法千分位（`1,234,567` 这类 `\d{1,3}(,\d{3})+`），`1,23`/`12,34.56`/`1,2,3` 等非法分组或未确认符号保留原样交严格校验拒绝，不静默改数 | 在 mapping 的 `amount_strategy`/`enums` 或源数据修正，不手改最终金额；用整数分核对；金额方向/符号/多币种歧义先让用户确认（报 `needs_user_confirmation`） |
| `rate_mismatch` / `rate_required` / `rate_invalid` / `orig_amount_required` | 历史外币快照缺少原币金额/汇率、汇率非法或不符合容差 | 由用户确认汇率与主币金额后再生成；不按浮点换算、不联网查汇率 |
| `invalid_date` | 日期格式不符合 `YYYY-MM-DD HH:MM[:SS]`，`auto`/`strptime` 策略无法识别，或带时间/非歧义格式的日历/时间非法（如 `2026-02-30 10:00`、`2026-08-15 24:00`、`2026-08-15 10:60`）；仅日期（如 `2026-08-15`、`2026-02-30`、`2024-02-29`）在 `auto` 下先按缺时间报 `needs_user_confirmation`，不算 `invalid_date`；带时间的合法闰日 `2024-02-29 10:00` 可用。XLSX 日期样式数值日期由 Skill 按工作簿 1900/1904 规则转换，1900 假闰日序列 60、负值或越界报 `invalid_date`；非日期样式数值保持原十进制文本，作为日期列再经日期校验得到 `invalid_date`；小数秒精确 half-up 到秒、按本地墙上时间不做时区换算 | 修正源/`date_strategy`；`auto` 识别常见无歧义文本日期（含全角数字/标点），但不猜缺时间/日序（歧义报 `needs_user_confirmation`）；补 `00:00:00` 等默认必须经用户确认；数值日期仅 Skill 侧支持，App 不解析数值日期，遇数值日期提示「日期列需为文本」，请先离线转为文本日期 |
| `needs_user_confirmation`（mapping/适配器） | `date_strategy.mode=auto` 遇到仅日期或日序不明确文本（如 `2026-08-15`、`15-08-2026`），或旧格式适配器遇到日期缺时间/负金额符号/确认取消等 | 让用户确认具体日期时间、本地时间假设与金额方向/类型后修正源或 mapping 并重跑；不猜默认时间、不猜正负号；generic mapping 的歧义金额列入 `ambiguities` 并逐项确认后才可 `run`/`verify` |
| `schema` 无效/`mapping_invalid`（`date_strategy`/`amount_strategy`） | `date_strategy.mode` 不是 `standard`/`strptime`/`auto`，或 `amount_strategy`/清洗字段类型不对 | 按 [source-mappings.md](source-mappings.md) 的 `rstar-mapping.v1` schema 修正；`strip_symbols`/`strip_thousands` 只写用户明确确认的清洗规则，固定适配器与 `safe_convert.py` 输出 v1 18 列不含 `h1:`；v2 `h1:` 由 `import_key.py` 生成/校验 |
| `mapping_not_draft` / `mapping_not_confirmed` | 把已确认文件当草案，或直接拿未确认 `draft` 去 `run`/`verify` | 先 `preview`，再让用户本地运行 `confirm` 生成 `work/receipts/mapping.confirmed.json`，然后 `run` + `verify` |
| `mapping_unconfirmed` / `mapping_schema_unsupported` | 统一包映射或账户确认件仍是草案、`status` 不是 `confirmed`、`confirmed` 不是 `true`、确认哈希或输入哈希不符，或把旧 `rstar-mapping.v1` 与新 `rstar-ledger-package-mapping.v1` 混用 | 按 [onboarding.md](onboarding.md) 的统一包流程重新审阅；只用 `ledger-package.mapping.{draft,confirmed}.json` 与可选 `ledger-package.accounts.{draft,confirmed}.json`，在本地 TTY 运行 `safe_convert.py confirm-package` 输入 `CONFIRM`，禁止手改确认字段或跨 schema 使用 |
| `non_interactive_rejected` / `confirmation_aborted` | `confirm-package` 在非 TTY、传入 `--yes`，或终端没有输入固定词 `CONFIRM` | 在用户自己的本地终端交互运行 `confirm-package` 并输入固定词 `CONFIRM`；脚本不提供自动确认开关，不写半成品 |
| `fabricated_field_rejected` | 统一包映射或账户草案给已声明缺失的分类、时间、期初余额或信用额度填了源数据或常数，或把敏感缺字段列为可推断 | 保持字段为空并在 `missing_fields_declared` 明示；删除编造的绑定、常数或推断，重新审阅映射；不得用常识补齐 |
| `conflicting_photo_sources` | `build_ledger_package.py` 的 `--source` 是含图 ZIP，同时又传入 `--photos-dir` | 只保留一个图片来源：直接使用含图 ZIP，或改传不含图源并保留 `--photos-dir`；不要混合后猜测图片顺序 |
| `invalid_package_layout` | 统一包根目录含白名单外的顶层文件/目录（如 `extra.txt`、`__MACOSX/`、`export-manifest.json` 或外层套壳目录） | 只保留根 `manifest.json`、可选 `accounts.csv`、`ledger.csv`/`ledger.xlsx`、`photos.csv` 与 `photos/**`；空 `photos/` 目录允许，其余顶层内容删除后重跑 |
| `package_version_unsupported` | `manifest.json.format` 是 `rstar-ledger-package-*` 的未来版本而非 `rstar-ledger-package-v1` | 不要改 manifest 降级；用同一版本的 Rstar App/Skill 升级后处理，或从原源重新生成 v1 包 |
| `file_too_large`（统一包 `photos.csv`） | 统一包 `photos.csv` 超过 8 MiB（旧 `photo-package-v1/v2` 保持原上限） | 精简图片引用清单后重新制作；不要截断 CSV 或手改 manifest 统计 |
| `artifact_row_count_mismatch` / `artifact_amount_mismatch` | 回执或包内行数不等于从源与确认映射重算的源/输出/排除行，或四类 `i64` 分总额有任一差异（差 1 分也拒绝） | 从原源、确认映射与严格 context 重新 `build_ledger_package.py` 并重跑 `verify-package`；不手改行、回执或金额 |
| `artifact_mismatch` / `hash_mismatch` / `accounts_required` | 源、确认映射、上下文、ZIP、任一成员或回执在确认后变化；包内容与重算结果不一致；含账户的包缺少确认账户文件 | 用 `verify-package` 查看 `checks`，保留原源并重新生成包与回执；若含账户，同时传入确认账户文件。不要手改 ZIP、`manifest.json`、`ledger.csv`、`accounts.csv`、`photos.csv` 或回执 |
| `mapping_confirmation_mismatch` | 确认后改了 mapping、源、表头或 context；或确认记录哈希不符 | 不要手改确认文件；按用户确认内容重做草案→`preview`→`confirm`→`run`/`verify` |
| `mapping_ambiguity_unconfirmed` / `mapping_ambiguity_requires_new_draft` | 歧义项未逐项确认，或用户选的候选与 `draft_choice` 不同 | 按用户选择修订草案（实现对应规则并更新 `draft_choice`）后重新 `preview`/`confirm`；未确认前保持 `draft` |
| `mapping_header_hash_mismatch` / `mapping_source_mismatch` / `mapping_source_format_mismatch` | 源表头、源文件字节或格式与 mapping 不一致（表头变了/文件被改） | 重新只读识别实际表头，按 8 类说明重新生成草案并让用户确认；固定适配器表头不匹配时重新导出源，不改 adapter 或 mapping 哈希 |
| `mapping_unbound_column` / `mapping_duplicate_target` / `mapping_missing_target` / `mapping_unknown_enum` / `mapping_unknown_field` / `mapping_incomplete` | 有数据作用的源列未绑定也未忽略、同一源列重复绑定、缺少必需目标绑定、枚举缺失或 schema 字段不合法 | 按 [source-mappings.md](source-mappings.md) 的 `rstar-mapping.v1` 字段约束逐列补齐；源文件没有的列不得写进绑定；不猜未知枚举 |
| `mapping_header_row_out_of_range` | `source_header_row` 超出源非空记录 | 重新核对说明段后的真实表头行号（第 1 行说明段时写 `2`） |
| `unknown_exclude_reason` | `exclude_rules[].reason` 不在固定枚举 | 只能用 `closed_order`/`failed_order`/`system_row`/`refund`/`neutral`/`duplicate`/`user_excluded` |
| `receipt_missing` / `receipt_incomplete` / `receipt_mismatch` / `artifact_missing` / `artifact_mismatch` / `receipt_snapshot_mismatch` | 缺 receipt、有 receipt 无输出、手写/修改 receipt，或事后改了源/mapping/context/输出 | 从原始源 + 已确认 mapping + 严格 context 重新 `run` 生成，再 `verify`；不要手写 receipt 或用旧 CLI 产物冒充最终交付 |
| `mapping_not_confirmed` / 直接交旧 CLI 结果 | 把 `draft`、无 receipt 输出或旧校验结果当最终交付 | 必须 `safe_convert.py verify` 退出 `0` 且 `verdict:"ok"`，并由 `validate_ledger_table.py ... --ledger-context ... --json` 通过 |
| `unsafe_path` / `hash_mismatch` / `orphan_photo` / `duplicate_entry` / `missing_photo` / `invalid_export_manifest` | 图片路径越界、图片/ZIP 被改、重名、缺图或导出清单不合法（含 v1/v2 manifest `format` 与账本版本不一致） | 从原图与确认 mapping 重新生成；不要手改 ZIP、`photos.csv` 或 `export-manifest.json`；校验失败不截断、不放宽 |
| `PHOTO_PKG_ERR:photo_row_not_allowed` | v2 图文包 `photos.csv` 或 manifest 跳过项指向 `退款子单`/`退款差额` 行 | 只对 `普通` 行映射/记录图片并重跑；退款行不允许挂图，不手改 ZIP |
| `export_limit_exceeded` / 单张 >8 MiB / 格式不支持 | 三类跳过合计超 5,000 条、`export-manifest.json` >1 MiB，或单张图超限/格式不支持 | 导出时按规范跳过并记录（`missing_photos`/`unsupported_photos`/`invalid_refs`）；超限必须拆分或减少后重跑，不手工截断清单 |
| `没有可转换的账目` | 标准账单 0 数据行或空账本 | 至少提供 1 条合法数据行后重跑；0 行不产包、不保留 ZIP/半成品 |
| `PHOTO_PKG_ERR:` 前缀错误 | 图文包离线校验失败（如 `invalid_zip`、`invalid_export_manifest`、`unsafe_path`） | 看 `errors[].code` 与 `detail` 修正输入或重新生成包；不要手改 ZIP |

## Phase 1 边界、缺失项与隐私

- **Q1 边界**：App 不做第三方/旧账单直导，也不自动建账户/分类/成员；第三方 8 类与旧 Rstar 导出只在转换 Skill 内离线转换。二进制 `.xls` 不支持；不要声称支持尚未内置的适配器。本 Skill 支持 v1/v2 标准账单与按内嵌账本版本识别的 `photo-package-v1`/`photo-package-v2` 图文包（v2 仅普通行可挂图）；App 端可用性以其发布版本为准。
- **缺失项清单**：`safe_convert.py missing-items --source <源> --mapping <draft-or-confirmed.json> --context <严格 ctx> [--out <本地 json>]` 只读输出确定性 `rstar-missing-items.v1` 本地 JSON（最多 200 项），列账户/大类/小类/成员/币种缺项、歧义候选 `ambiguous:true`/`candidates` 与跨父组同名冲突；行级判定与严格校验对齐，坏日期/金额/快照/汇率/不支持币种等整行跳过；借贷行带 `借贷对方` 而 strict context 缺 `members` 键报 `context_incomplete`。不自动建项、不写 App 数据库/账本；固定适配器、`safe_convert.py`、`missing-items` 与 v1 输出不承载 `h1:` 或重复/冲突报告。v2 文件校验与 `import_key.py make/validate/report` 提供 `h1:` 生成/校验/文件内重复报告；图文包 v1/v2 脚本只做本地文件制作与校验，不导出 App 账本、不写 App 数据库、不实现 App 导出前预检；重复/冲突默认整单拒绝、无跳过/覆盖。
- **公式样文本**：以 `= + - @` 开头的正常文本字段按普通文本保存/校验，XLSX 写文本单元格而非 `<f>` 公式，可安全往返；公式单元格 `<f>` 本身仍报 `formula_not_allowed`。
- **隐私**：错误、报告与缺失项摘要不回显源原文、备注、逐行金额、账户/卡号、订单号、名称、个人/绝对路径或损坏 `img_json`；receipt 不回显源原文/备注/逐行金额/账户卡号/订单号/名称/绝对路径，但按设计含行数、排除计数与 `total_amount_cents` 总金额等聚合摘要，分享前请脱敏。缺项名称只写入显式本地 JSON，不进入错误 JSON、receipt 或日志。脚本本地离线、零联网、零上传；模型只提草案与问题，真实数据先取得明确同意并脱敏，用户本地确认后才由脚本重放。

## 重跑顺序（避免漏步）

1. 先修严格 context：`make_book_context.py --out work/book-context.v1.json`（或修正 JSON）后，用 `validate_ledger_table.py ... --ledger-context work/book-context.v1.json --json` 确认上下文本身可用。
2. 第三方 mapping 重新 `preview` → 用户逐项确认 `confirm` → `run` → `verify`；固定适配器输出同样进入严格校验。
3. 图文包三条命令都带同一个 `--ledger-context`，成功后 `validate_photo_package.py <zip> --ledger-context <ctx>` 复核。
4. 最后按 [onboarding.md](onboarding.md) 的「导入前验收」逐项核对；不要为了通过检查删功能、删 context 检查或改最终金额/日期。
